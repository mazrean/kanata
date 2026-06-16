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

/// bootstrap token を使って client CSR を提出し、csrapprover の自動承認を待って
/// node client cert を取得する独立前段関数。
///
/// 取得した (NIOSSLCertificate, NIOSSLPrivateKey) で x509 authentication の
/// RawRestClient を再生成し、以降の全コンポーネントに渡すことで
/// apiserver アクセスが system:node:<nodeName> identity になる。
///
/// bootstrap 失敗時は throws して kanata 起動を fail させる
/// (admin kubeconfig への暗黙フォールバック禁止 — M10 哲学)。
///
/// - Parameters:
///   - bootstrapToken: `kubeadm token create --ttl=0` で発行したトークン文字列
///   - nodeName: 登録 node 名(CN=system:node:<nodeName> に使用)
///   - baseConfig: kubeconfig から取得した KubernetesClientConfig(masterURL/trustRoots 等を流用)
///   - runDir: node-client.crt / node-client.key の保存先ディレクトリ
///   - approvalTimeoutSeconds: csrapprover による承認を待つ最大秒数(デフォルト 120s)
///   - logger: ログ出力先
/// - Returns: (NIOSSLCertificate, NIOSSLPrivateKey) — x509 RawRestClient の生成に使う
public func clientCSRBootstrap(
    bootstrapToken: String,
    nodeName: String,
    baseConfig: KubernetesClientConfig,
    runDir: String,
    approvalTimeoutSeconds: Int = 120,
    logger: Logger
) async throws -> (NIOSSLCertificate, NIOSSLPrivateKey) {
    // 1. bootstrap token 用の一時 RawRestClient を生成(.bearer)
    //    masterURL / trustRoots / timeout はベース config から流用して apiserver に繋ぐ。
    //    この client は bootstrap 完了後に捨てる(スコープ外で解放)。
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

    // 2. client CSR と秘密鍵を生成(SAN なし — client cert には SAN 不要)
    let (csrPEM, keyPEM) = try generateClientCSR(nodeName: nodeName)
    logger.info(
        "ClientCSRBootstrapper: client CSR generated",
        metadata: ["node": .string(nodeName)]
    )

    // 3. CSR を apiserver に提出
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

    // 4. csrapprover による自動承認 + certificate をポーリング待ち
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
    // bootstrapClient はここでスコープ外になり解放される

    // 5. PEM をパース
    let certs = try NIOSSLCertificate.fromPEMBytes(Array(certPEM.utf8))
    guard let cert = certs.first else {
        throw ClientCSRBootstrapError.certDecodeFailed
    }
    let key = try NIOSSLPrivateKey(bytes: Array(keyPEM.utf8), format: .pem)

    // 6. node-client.crt / node-client.key をディスクに保存(e2e がパスで検証する)
    saveClientCertAndKey(certPEM: certPEM, keyPEM: keyPEM, runDir: runDir, logger: logger)

    return (cert, key)
}

// MARK: - Private helpers

/// openssl で client auth 向け CSR と秘密鍵を生成する。
///
/// serving CSR(CSRManager.generateCSR)との違い:
///   - `-addext subjectAltName` を付けない(client cert に SAN は不要)
///   - 一時ファイルは UUID 名を使い並行テストの競合を防ぐ(M10 知見)
private func generateClientCSR(nodeName: String) throws -> (csrPEM: String, keyPEM: String) {
    let tmpDir = FileManager.default.temporaryDirectory
    let uid = UUID().uuidString
    let keyPath = tmpDir.appendingPathComponent("kanata-node-client-key-\(uid).pem").path
    let csrPath = tmpDir.appendingPathComponent("kanata-node-client-\(uid).csr").path

    defer {
        // 一時ファイルを確実に削除する(テスト flaky 回避、M10 知見)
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
        // SAN なし: client cert は CN/O で認証され SAN は不要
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

// MARK: - buildClientCSRBody (internal, テスト可能)

/// client CSR POST body を組み立てる純粋関数。テスト可能。
///
/// signerName は固定で `kubernetes.io/kube-apiserver-client-kubelet`。
/// usages は `["digital signature", "client auth"]`。
/// CSRManager.buildCSRBody と同構造だが、KubeletServer モジュールに依存しない。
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

/// client CSR を apiserver に POST する。
///
/// signerName=kubernetes.io/kube-apiserver-client-kubelet + usages=[digital signature, client auth]
/// で提出すると kube-controller-manager の csrapprover が
/// requestor(system:bootstrappers グループ)を確認して自動承認する。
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

/// CSR が承認されて `status.certificate` が埋まるまで 2s 間隔でポーリングする。
///
/// approvalTimeoutSeconds を超えたらエラー(フェイルファースト)。
/// どの段階で失敗したかをログに出力する。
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
            // 承認/拒否の conditions を確認してログに出す
            if let status = json["status"] as? [String: Any] {
                if let conditions = status["conditions"] as? [[String: Any]] {
                    for cond in conditions {
                        let condType = cond["type"] as? String ?? ""
                        let reason = cond["reason"] as? String ?? ""
                        if condType == "Denied" {
                            // 拒否された場合は即座に失敗(タイムアウト待ち不要)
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
                   // Kubernetes は PEM をそのまま base64 エンコードするため
                   // 改行文字が含まれる。.ignoreUnknownCharacters で許容する。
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

/// node-client.crt / node-client.key を runDir に保存する(e2e が検証する)。
/// key は 0600 で保護する。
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
        // 保存失敗はログ警告のみ(cert はメモリ内で有効なので起動は継続)
        logger.warning(
            "ClientCSRBootstrapper: failed to save node client cert/key",
            metadata: ["error": .string("\(error)")]
        )
    }
}
