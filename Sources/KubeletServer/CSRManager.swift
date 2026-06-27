import Foundation
import KanataCore
import Logging
import NIOSSL

// MARK: - CSRManager

/// Actor that manages the lifecycle of Kubernetes kubelet-serving CSRs.
///
/// Responsibilities:
///   1. `bootstrap()` — Issues a CSR at startup, waits until approved, and retrieves the first cert.
///      Failure due to approval timeout (60s) → fails kanata startup (implicit fallback is forbidden).
///   2. `run()` — Renewal loop at expirationSeconds × 0.8 intervals.
///      On renewal failure, retains the old cert (same pattern as TokenManager). Graceful stop on Task cancellation.
///   3. Calls `ServingCertHolder.update()` only on successful renewal.
///
/// CSR generation: generateCSR(ip:nodeName:) → openssl without -x509 (CSR only).
/// CSR submission: POST /apis/certificates.k8s.io/v1/certificatesigningrequests.
/// CSR retrieval: polls GET .../<name> every 2 seconds.
public actor CSRManager {

    // MARK: - Types

    private enum CSRError: Error, CustomStringConvertible {
        case csrGenerationFailed(exitCode: Int32)
        case submitFailed(statusCode: Int, body: String)
        case approvalTimeout(csrName: String)
        case certDecodeFailed

        var description: String {
            switch self {
            case .csrGenerationFailed(let code):
                return "openssl CSR generation failed (exit \(code))"
            case .submitFailed(let code, let body):
                return "CSR submit API returned \(code): \(body)"
            case .approvalTimeout(let name):
                return "CSR approval timed out: \(name)"
            case .certDecodeFailed:
                return "CSR certificate PEM decode failed"
            }
        }
    }

    // MARK: - Properties

    private let nodeName: String
    private let rawRestClient: any RawRestClient
    private let holder: ServingCertHolder
    private let logger: Logger

    /// CSR expiration in seconds. Renewal is triggered at × 0.8 of this value.
    private let expirationSeconds: Int

    /// Timeout in seconds for polling until approval.
    private let approvalTimeoutSeconds: Int

    /// Directory where cert/key files are saved.
    private let runDir: String

    /// List of DNS names to add to the CSR/SAN (e.g., all node names for multi-node setups).
    /// ADR-0023 N-12: used for TLS certificate verification when the apiserver connects to each kubelet port.
    private let additionalDNSNames: [String]

    // MARK: - Init

    public init(
        nodeName: String,
        rawRestClient: any RawRestClient,
        holder: ServingCertHolder,
        runDir: String,
        expirationSeconds: Int = 86400,
        approvalTimeoutSeconds: Int = 60,
        additionalDNSNames: [String] = [],
        logger: Logger
    ) {
        self.nodeName = nodeName
        self.rawRestClient = rawRestClient
        self.holder = holder
        self.runDir = runDir
        self.expirationSeconds = expirationSeconds
        self.approvalTimeoutSeconds = approvalTimeoutSeconds
        self.additionalDNSNames = additionalDNSNames
        self.logger = logger
    }

    // MARK: - Public API

    /// Synchronously fetches the first cert before startup and initializes ServingCertHolder.
    ///
    /// On approval timeout, throws an error to fail kanata startup
    /// (implicit fallback to self-signed is forbidden).
    /// On success, initializes the holder's cert with the CSR-signed cert.
    public func bootstrap() async throws {
        logger.info("CSRManager: bootstrap — issuing first CSR", metadata: ["node": .string(nodeName)])
        let (cert, key) = try await issueAndAwaitCert()
        holder.update(cert: cert, key: key)
        logger.info("CSRManager: bootstrap complete")
    }

    /// Static factory that creates and returns a ServingCertHolder.
    ///
    /// Uses a self-signed cert as the initial value of the holder before `bootstrap()` runs.
    /// After bootstrap succeeds, the holder's cert is replaced with the CSR-signed cert.
    ///
    /// - Parameters:
    ///   - ip: Primary IP address to include in the certificate SAN.
    ///   - additionalDNSNames: Additional DNS SAN entries (e.g., all node names for multi-node setups).
    public static func makeHolder(ip: String, additionalDNSNames: [String] = []) throws -> ServingCertHolder {
        let (cert, key) = try generateSelfSignedCert(ip: ip, additionalDNSNames: additionalDNSNames)
        return ServingCertHolder(cert: cert, key: key)
    }

    /// Starts the renewal loop. Run inside a TaskGroup; stops on Task cancellation.
    ///
    /// Same pattern as TokenManager.run(:):
    ///   - Success → holder.update() → sleep for expirationSeconds × 0.8
    ///   - Failure → retain old cert → retry after 30 seconds
    public func run() async {
        while !Task.isCancelled {
            let sleepSeconds = Double(expirationSeconds) * 0.8
            logger.debug("CSRManager: next renewal in \(Int(sleepSeconds))s")
            do {
                try await Task.sleep(for: .seconds(sleepSeconds))
            } catch {
                break  // cancelled
            }
            guard !Task.isCancelled else { break }

            do {
                let (cert, key) = try await issueAndAwaitCert()
                holder.update(cert: cert, key: key)
                logger.info("CSRManager: cert renewed", metadata: ["node": .string(nodeName)])
            } catch is CancellationError {
                break
            } catch {
                if Task.isCancelled { break }
                logger.warning(
                    "CSRManager: renewal failed, retrying in 30s",
                    metadata: ["error": .string("\(error)")]
                )
                try? await Task.sleep(for: .seconds(30))
            }
        }
        logger.debug("CSRManager: stopped")
    }

    // MARK: - Private

    /// Runs the full pipeline: CSR generation → submission → approval polling → cert decode.
    private func issueAndAwaitCert() async throws -> (NIOSSLCertificate, NIOSSLPrivateKey) {
        let ip = primaryIPv4Address() ?? "127.0.0.1"
        let csrName = "kanata-\(nodeName)-\(Int(Date().timeIntervalSince1970))"

        // 1. Generate CSR + private key
        let (csrPEM, keyPEM) = try generateCSR(ip: ip, nodeName: nodeName, additionalDNSNames: additionalDNSNames)

        // 2. Submit the CSR
        try await submitCSR(csrName: csrName, csrPEM: csrPEM)
        logger.info("CSRManager: CSR submitted", metadata: ["name": .string(csrName)])

        // 3. Wait for approval and signed cert
        let certPEM = try await pollForCertificate(csrName: csrName)
        logger.info("CSRManager: cert approved and issued", metadata: ["name": .string(csrName)])

        // 4. Decode PEM
        let certs = try NIOSSLCertificate.fromPEMBytes(Array(certPEM.utf8))
        guard let cert = certs.first else {
            throw CSRError.certDecodeFailed
        }
        let key = try NIOSSLPrivateKey(bytes: Array(keyPEM.utf8), format: .pem)

        // 5. Save to disk (0600)
        saveCertAndKey(certPEM: certPEM, keyPEM: keyPEM)

        return (cert, key)
    }

    /// Generates a server-side CSR and private key using openssl.
    ///
    /// Same as `generateSelfSignedCert` but without `-x509`,
    /// and with `-subj "/O=system:nodes/CN=system:node:<nodeName>"` + SAN.
    ///
    /// - Parameters:
    ///   - ip: Primary IP address to include in the certificate SAN.
    ///   - nodeName: Node name. Used in both the SAN DNS entry and CN.
    ///   - additionalDNSNames: Additional DNS SAN entries (e.g., other node names for multi-node setups).
    ///     ADR-0023 N-12: used for TLS certificate verification when the apiserver connects to each kubelet port.
    private func generateCSR(ip: String, nodeName: String, additionalDNSNames: [String] = []) throws -> (csrPEM: String, keyPEM: String) {
        let tmpDir = FileManager.default.temporaryDirectory
        let keyPath = tmpDir.appendingPathComponent("kanata-kubelet-csr-key.pem").path
        let csrPath = tmpDir.appendingPathComponent("kanata-kubelet.csr").path

        // Build SAN entries. Always include nodeName; append additional DNS names afterward.
        var sanParts = ["IP:\(ip)", "IP:127.0.0.1", "DNS:\(nodeName)"]
        for dns in additionalDNSNames where !dns.isEmpty && dns != nodeName {
            sanParts.append("DNS:\(dns)")
        }
        let san = sanParts.joined(separator: ",")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        proc.arguments = [
            "req", "-newkey", "rsa:2048",
            "-keyout", keyPath, "-out", csrPath,
            "-nodes",
            "-subj", "/O=system:nodes/CN=system:node:\(nodeName)",
            "-addext", "subjectAltName=\(san)",
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw CSRError.csrGenerationFailed(exitCode: proc.terminationStatus)
        }

        let csrPEM = try String(contentsOfFile: csrPath, encoding: .utf8)
        let keyPEM = try String(contentsOfFile: keyPath, encoding: .utf8)
        return (csrPEM, keyPEM)
    }

    /// Submits a CertificateSigningRequest to the apiserver.
    private func submitCSR(csrName: String, csrPEM: String) async throws {
        let path = "/apis/certificates.k8s.io/v1/certificatesigningrequests"
        let bodyData = try CSRManager.buildCSRBody(
            csrName: csrName,
            csrPEM: csrPEM,
            signerName: "kubernetes.io/kubelet-serving",
            expirationSeconds: expirationSeconds,
            usages: ["digital signature", "server auth"]
        )
        let response = try await rawRestClient.post(path: path, body: bodyData)

        guard (200..<300).contains(response.statusCode) else {
            let bodyStr = response.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            throw CSRError.submitFailed(statusCode: response.statusCode, body: bodyStr)
        }
    }

    /// Pure function that builds the CSR POST body. Testable.
    ///
    /// - Parameters:
    ///   - csrName: CSR resource name
    ///   - csrPEM: CSR PEM string generated by openssl
    ///   - signerName: signerName field (e.g., `kubernetes.io/kubelet-serving`)
    ///   - expirationSeconds: spec.expirationSeconds
    ///   - usages: spec.usages list
    /// - Returns: JSON-serialized `Data`
    static func buildCSRBody(
        csrName: String,
        csrPEM: String,
        signerName: String,
        expirationSeconds: Int,
        usages: [String]
    ) throws -> Data {
        // Base64-encode the CSR PEM (-----BEGIN CERTIFICATE REQUEST----- block as-is)
        let csrBase64 = Data(csrPEM.utf8).base64EncodedString()

        let body: [String: Any] = [
            "apiVersion": "certificates.k8s.io/v1",
            "kind": "CertificateSigningRequest",
            "metadata": ["name": csrName],
            "spec": [
                "request": csrBase64,
                "signerName": signerName,
                "expirationSeconds": expirationSeconds,
                "usages": usages,
            ] as [String: Any],
        ]

        return try JSONSerialization.data(withJSONObject: body)
    }

    /// Polls every 2 seconds until the CSR is approved and `status.certificate` is populated.
    private func pollForCertificate(csrName: String) async throws -> String {
        let path = "/apis/certificates.k8s.io/v1/certificatesigningrequests/\(csrName)"
        var elapsed = 0

        while elapsed < approvalTimeoutSeconds {
            try Task.checkCancellation()

            let response = try await rawRestClient.get(path: path)
            if (200..<300).contains(response.statusCode),
                let data = response.body,
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let status = json["status"] as? [String: Any],
                let certBase64 = status["certificate"] as? String,
                !certBase64.isEmpty,
                let certData = Data(base64Encoded: certBase64),
                let certPEM = String(data: certData, encoding: .utf8)
            {
                return certPEM
            }

            try await Task.sleep(for: .seconds(2))
            elapsed += 2
        }

        throw CSRError.approvalTimeout(csrName: csrName)
    }

    /// Saves cert/key to `<runDir>/kubelet-serving.{crt,key}`.
    /// The key is protected with 0600 permissions.
    private func saveCertAndKey(certPEM: String, keyPEM: String) {
        let certPath = "\(runDir)/kubelet-serving.crt"
        let keyPath = "\(runDir)/kubelet-serving.key"
        do {
            try certPEM.write(toFile: certPath, atomically: true, encoding: .utf8)
            try keyPEM.write(toFile: keyPath, atomically: true, encoding: .utf8)
            // key: 0600 permissions
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyPath)
            logger.debug(
                "CSRManager: cert/key saved",
                metadata: ["cert": .string(certPath), "key": .string(keyPath)]
            )
        } catch {
            logger.warning(
                "CSRManager: failed to save cert/key",
                metadata: ["error": .string("\(error)")]
            )
        }
    }
}
