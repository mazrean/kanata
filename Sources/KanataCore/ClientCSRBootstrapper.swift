import Foundation
import Logging
import NIOSSL
import SwiftkubeClient

// MARK: - ClientCSRBootstrapError

enum ClientCSRBootstrapError: Error, CustomStringConvertible {
    case bootstrapTokenEmpty
    case csrGenerationFailed(exitCode: Int32)
    case submitFailed(statusCode: Int, body: String)
    case approvalTimeout(csrName: String)
    case certDecodeFailed

    var description: String {
        switch self {
        case .bootstrapTokenEmpty:
            return "bootstrap-mode=on requires --bootstrap-token"
        case .csrGenerationFailed(let code):
            return "openssl client CSR generation failed (exit \(code))"
        case .submitFailed(let code, let body):
            return "client CSR submit returned \(code): \(body)"
        case .approvalTimeout(let name):
            return "client CSR approval timed out after waiting: \(name)"
        case .certDecodeFailed:
            return "client CSR certificate PEM decode failed"
        }
    }
}

// MARK: - clientCSRBootstrap

/// Standalone pre-initialization function that submits a client CSR using a bootstrap token,
/// waits for automatic approval by csrapprover, and retrieves the node client certificate.
///
/// The returned (NIOSSLCertificate, NIOSSLPrivateKey) is used to recreate the RawRestClient
/// with x509 authentication so that all subsequent API server accesses use the
/// system:node:<nodeName> identity.
///
/// On bootstrap failure, this function throws and causes the kanata startup to fail.
/// (Silent fallback to the admin kubeconfig is forbidden — M10 philosophy.)
///
/// - Parameters:
///   - bootstrapToken: Token string issued by `kubeadm token create --ttl=0`
///   - nodeName: Registered node name (used as CN=system:node:<nodeName>)
///   - baseConfig: KubernetesClientConfig from the kubeconfig (masterURL/trustRoots etc. are reused)
///   - runDir: Directory in which to save node-client.crt / node-client.key
///   - approvalTimeoutSeconds: Maximum seconds to wait for csrapprover approval (default 120s)
///   - logger: Logger
/// - Returns: (NIOSSLCertificate, NIOSSLPrivateKey) — used to create an x509 RawRestClient
public func clientCSRBootstrap(
    bootstrapToken: String,
    nodeName: String,
    baseConfig: KubernetesClientConfig,
    runDir: String,
    approvalTimeoutSeconds: Int = 120,
    logger: Logger
) async throws -> (NIOSSLCertificate, NIOSSLPrivateKey) {
    // 1. Create a temporary RawRestClient for the bootstrap token (.bearer).
    //    Reuse masterURL / trustRoots / timeout from the base config to reach the apiserver.
    //    This client is discarded after bootstrap completes (released when it goes out of scope).
    let bootstrapConfig = KubernetesClientConfig(
        masterURL: baseConfig.masterURL,
        namespace: baseConfig.namespace,
        authentication: .bearer(token: bootstrapToken),
        trustRoots: baseConfig.trustRoots,
        insecureSkipTLSVerify: baseConfig.insecureSkipTLSVerify,
        timeout: baseConfig.timeout,
        redirectConfiguration: baseConfig.redirectConfiguration
    )
    let bootstrapClient = try KubernetesRawRestClient(config: bootstrapConfig, logger: logger)

    // 2. Generate the client CSR and private key (no SAN — client certs do not require it).
    let (csrPEM, keyPEM) = try generateClientCSR(nodeName: nodeName)
    logger.info(
        "ClientCSRBootstrapper: client CSR generated",
        metadata: ["node": .string(nodeName)]
    )

    // 3. Submit the CSR to the apiserver.
    let csrName = "kanata-node-\(nodeName)-\(Int(Date().timeIntervalSince1970))"
    try await submitClientCSR(
        csrName: csrName,
        csrPEM: csrPEM,
        rawRestClient: bootstrapClient,
        logger: logger
    )
    logger.info(
        "ClientCSRBootstrapper: client CSR submitted, waiting for approval",
        metadata: ["name": .string(csrName), "timeout": .stringConvertible(approvalTimeoutSeconds)]
    )

    // 4. Wait for automatic approval by csrapprover and poll for the certificate.
    let certPEM = try await pollForClientCertificate(
        csrName: csrName,
        rawRestClient: bootstrapClient,
        approvalTimeoutSeconds: approvalTimeoutSeconds,
        logger: logger
    )
    logger.info(
        "ClientCSRBootstrapper: client cert approved and issued",
        metadata: ["name": .string(csrName)]
    )
    // bootstrapClient goes out of scope here and is released.

    // 5. Parse the PEM.
    let certs = try NIOSSLCertificate.fromPEMBytes(Array(certPEM.utf8))
    guard let cert = certs.first else {
        throw ClientCSRBootstrapError.certDecodeFailed
    }
    let key = try NIOSSLPrivateKey(bytes: Array(keyPEM.utf8), format: .pem)

    // 6. Save node-client.crt / node-client.key to disk (verified by e2e tests via path).
    saveClientCertAndKey(certPEM: certPEM, keyPEM: keyPEM, runDir: runDir, logger: logger)

    return (cert, key)
}

// MARK: - Private helpers

/// Generates a client-auth CSR and private key using openssl.
///
/// Differences from the serving CSR (CSRManager.generateCSR):
///   - Does not pass `-addext subjectAltName` (client certs do not require SANs)
///   - Uses UUID-named temporary files to prevent conflicts in parallel tests (M10 lesson)
private func generateClientCSR(nodeName: String) throws -> (csrPEM: String, keyPEM: String) {
    let tmpDir = FileManager.default.temporaryDirectory
    let uid = UUID().uuidString
    let keyPath = tmpDir.appendingPathComponent("kanata-node-client-key-\(uid).pem").path
    let csrPath = tmpDir.appendingPathComponent("kanata-node-client-\(uid).csr").path

    defer {
        // Always delete temporary files (prevents test flakiness — M10 lesson).
        try? FileManager.default.removeItem(atPath: keyPath)
        try? FileManager.default.removeItem(atPath: csrPath)
    }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    proc.arguments = [
        "req", "-newkey", "rsa:2048",
        "-keyout", keyPath, "-out", csrPath,
        "-nodes",
        "-subj", "/O=system:nodes/CN=system:node:\(nodeName)",
        // No SAN: client certs authenticate via CN/O and do not require SANs.
    ]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    try proc.run()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0 else {
        throw ClientCSRBootstrapError.csrGenerationFailed(exitCode: proc.terminationStatus)
    }

    let csrPEM = try String(contentsOfFile: csrPath, encoding: .utf8)
    let keyPEM = try String(contentsOfFile: keyPath, encoding: .utf8)
    return (csrPEM, keyPEM)
}

// MARK: - buildClientCSRBody (internal, testable)

/// Pure function that builds the client CSR POST body. Testable.
///
/// signerName is fixed to `kubernetes.io/kube-apiserver-client-kubelet`.
/// usages are `["digital signature", "client auth"]`.
/// Same structure as CSRManager.buildCSRBody but without a dependency on the KubeletServer module.
func buildClientCSRBody(csrName: String, csrPEM: String) throws -> Data {
    let csrBase64 = Data(csrPEM.utf8).base64EncodedString()
    let body: [String: Any] = [
        "apiVersion": "certificates.k8s.io/v1",
        "kind": "CertificateSigningRequest",
        "metadata": ["name": csrName],
        "spec": [
            "request": csrBase64,
            "signerName": "kubernetes.io/kube-apiserver-client-kubelet",
            "usages": ["digital signature", "client auth"],
        ] as [String: Any],
    ]
    return try JSONSerialization.data(withJSONObject: body)
}

/// POSTs the client CSR to the apiserver.
///
/// Submitting with signerName=kubernetes.io/kube-apiserver-client-kubelet and
/// usages=[digital signature, client auth] causes the csrapprover in
/// kube-controller-manager to verify the requestor (system:bootstrappers group) and auto-approve.
private func submitClientCSR(
    csrName: String,
    csrPEM: String,
    rawRestClient: any RawRestClient,
    logger: Logger
) async throws {
    let path = "/apis/certificates.k8s.io/v1/certificatesigningrequests"
    let bodyData = try buildClientCSRBody(csrName: csrName, csrPEM: csrPEM)
    let response = try await rawRestClient.post(path: path, body: bodyData)

    guard (200..<300).contains(response.statusCode) else {
        let bodyStr = response.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        logger.error(
            "ClientCSRBootstrapper: client CSR submit failed",
            metadata: [
                "statusCode": .stringConvertible(response.statusCode),
                "body": .string(String(bodyStr.prefix(500))),
            ]
        )
        throw ClientCSRBootstrapError.submitFailed(statusCode: response.statusCode, body: bodyStr)
    }
}

/// Polls at 2-second intervals until the CSR is approved and `status.certificate` is populated.
///
/// Throws an error (fail-fast) if approvalTimeoutSeconds is exceeded.
/// Logs the failure stage if any step fails.
private func pollForClientCertificate(
    csrName: String,
    rawRestClient: any RawRestClient,
    approvalTimeoutSeconds: Int,
    logger: Logger
) async throws -> String {
    let path = "/apis/certificates.k8s.io/v1/certificatesigningrequests/\(csrName)"
    var elapsed = 0

    while elapsed < approvalTimeoutSeconds {
        try Task.checkCancellation()

        let response = try await rawRestClient.get(path: path)
        if (200..<300).contains(response.statusCode),
            let data = response.body,
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            // Inspect approval/denial conditions and log them.
            if let status = json["status"] as? [String: Any] {
                if let conditions = status["conditions"] as? [[String: Any]] {
                    for cond in conditions {
                        let condType = cond["type"] as? String ?? ""
                        let reason = cond["reason"] as? String ?? ""
                        if condType == "Denied" {
                            // Denied — fail immediately without waiting for timeout.
                            logger.error(
                                "ClientCSRBootstrapper: client CSR was Denied",
                                metadata: [
                                    "name": .string(csrName),
                                    "reason": .string(reason),
                                ]
                            )
                            throw ClientCSRBootstrapError.approvalTimeout(csrName: csrName)
                        }
                    }
                }
                if let certBase64 = status["certificate"] as? String,
                    !certBase64.isEmpty,
                    // Kubernetes base64-encodes the raw PEM, which contains newlines.
                    // Use .ignoreUnknownCharacters to tolerate them.
                    let certData = Data(base64Encoded: certBase64, options: .ignoreUnknownCharacters),
                    let certPEM = String(data: certData, encoding: .utf8)
                {
                    return certPEM
                }
            }
        }

        logger.debug(
            "ClientCSRBootstrapper: waiting for approval",
            metadata: [
                "name": .string(csrName),
                "elapsed": .stringConvertible(elapsed),
            ]
        )
        try await Task.sleep(for: .seconds(2))
        elapsed += 2
    }

    logger.error(
        "ClientCSRBootstrapper: approval timed out",
        metadata: [
            "name": .string(csrName),
            "timeoutSeconds": .stringConvertible(approvalTimeoutSeconds),
        ]
    )
    throw ClientCSRBootstrapError.approvalTimeout(csrName: csrName)
}

/// Saves node-client.crt / node-client.key to runDir (verified by e2e tests).
/// The key is protected with 0600 permissions.
private func saveClientCertAndKey(
    certPEM: String,
    keyPEM: String,
    runDir: String,
    logger: Logger
) {
    let certPath = "\(runDir)/node-client.crt"
    let keyPath = "\(runDir)/node-client.key"
    do {
        try certPEM.write(toFile: certPath, atomically: true, encoding: .utf8)
        try keyPEM.write(toFile: keyPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyPath)
        logger.info(
            "ClientCSRBootstrapper: node client cert/key saved",
            metadata: ["cert": .string(certPath), "key": .string(keyPath)]
        )
    } catch {
        // A save failure only emits a warning log. The cert remains valid in memory, so startup continues.
        logger.warning(
            "ClientCSRBootstrapper: failed to save node client cert/key",
            metadata: ["error": .string("\(error)")]
        )
    }
}
