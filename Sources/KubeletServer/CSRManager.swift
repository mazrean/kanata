import Foundation
import KanataCore
import Logging
import NIOSSL

// MARK: - CSRManager

/// Kubernetes kubelet-serving CSR のライフサイクルを管理する actor。
///
/// 責務:
///   1. `bootstrap()` — 起動時に CSR を発行し、承認されるまで待機して最初の cert を取得。
///      承認タイムアウト(60s)で失敗 → kanata 起動を fail(暗黙フォールバック禁止)。
///   2. `run()` — expirationSeconds × 0.8 の間隔で renewal ループ。
///      renewal 失敗は旧 cert を維持(TokenManager と同型)。Task キャンセルで graceful 停止。
///   3. renewal 成功時のみ `ServingCertHolder.update()` を呼び出す。
///
/// CSR 生成: generateCSR(ip:nodeName:) → openssl で自己署名(-x509 なし、CSR のみ)。
/// CSR 提出: POST /apis/certificates.k8s.io/v1/certificatesigningrequests。
/// CSR 取得: GET .../<name> を 2s 間隔ポーリング。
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

    /// CSR 有効期限(秒)。renewal は × 0.8 のタイミング。
    private let expirationSeconds: Int

    /// 承認待ちポーリングのタイムアウト(秒)。
    private let approvalTimeoutSeconds: Int

    /// cert/key 保存ディレクトリ。
    private let runDir: String

    /// CSR/SAN に追加する DNS 名のリスト(マルチノード時の全ノード名など)。
    /// ADR-0023 N-12: apiserver が各 kubelet ポートへ TLS 接続する際の証明書検証に使う。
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

    /// 起動前に最初の cert を同期取得し、ServingCertHolder を生成して返す。
    ///
    /// 承認タイムアウトで失敗した場合はエラーをスローして kanata 起動を fail させる
    /// (自己署名への暗黙フォールバック禁止)。
    /// 成功した場合は holder の cert を CSR 署名済み cert で初期化して返す。
    public func bootstrap() async throws {
        logger.info("CSRManager: bootstrap — issuing first CSR", metadata: ["node": .string(nodeName)])
        let (cert, key) = try await issueAndAwaitCert()
        holder.update(cert: cert, key: key)
        logger.info("CSRManager: bootstrap complete")
    }

    /// ServingCertHolder を生成して返す静的ファクトリ。
    ///
    /// `bootstrap()` の前に holder の初期値として自己署名 cert を使う。
    /// bootstrap 成功後に holder の cert が CSR 署名済みに差し替わる。
    ///
    /// - Parameters:
    ///   - ip: 証明書の SAN に含める主 IP アドレス。
    ///   - additionalDNSNames: 追加する DNS SAN エントリ(マルチノード時の全ノード名など)。
    public static func makeHolder(ip: String, additionalDNSNames: [String] = []) throws -> ServingCertHolder {
        let (cert, key) = try generateSelfSignedCert(ip: ip, additionalDNSNames: additionalDNSNames)
        return ServingCertHolder(cert: cert, key: key)
    }

    /// renewal ループを起動する。TaskGroup 内で実行し、Task キャンセルで停止。
    ///
    /// TokenManager.run(:) と同型:
    ///   - 成功 → holder.update() → expirationSeconds × 0.8 スリープ
    ///   - 失敗 → 旧 cert 維持 → 30s 後に再試行
    public func run() async {
        while !Task.isCancelled {
            let sleepSeconds = Double(expirationSeconds) * 0.8
            logger.debug("CSRManager: next renewal in \(Int(sleepSeconds))s")
            do {
                try await Task.sleep(for: .seconds(sleepSeconds))
            } catch {
                break  // キャンセル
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

    /// CSR 生成 → 提出 → 承認待ち → cert デコード まで一気通貫で実行する。
    private func issueAndAwaitCert() async throws -> (NIOSSLCertificate, NIOSSLPrivateKey) {
        let ip = primaryIPv4Address() ?? "127.0.0.1"
        let csrName = "kanata-\(nodeName)-\(Int(Date().timeIntervalSince1970))"

        // 1. CSR + 秘密鍵を生成
        let (csrPEM, keyPEM) = try generateCSR(ip: ip, nodeName: nodeName, additionalDNSNames: additionalDNSNames)

        // 2. CSR を提出
        try await submitCSR(csrName: csrName, csrPEM: csrPEM)
        logger.info("CSRManager: CSR submitted", metadata: ["name": .string(csrName)])

        // 3. 承認 + 署名済み cert を待つ
        let certPEM = try await pollForCertificate(csrName: csrName)
        logger.info("CSRManager: cert approved and issued", metadata: ["name": .string(csrName)])

        // 4. PEM デコード
        let certs = try NIOSSLCertificate.fromPEMBytes(Array(certPEM.utf8))
        guard let cert = certs.first else {
            throw CSRError.certDecodeFailed
        }
        let key = try NIOSSLPrivateKey(bytes: Array(keyPEM.utf8), format: .pem)

        // 5. ディスクに保存(0600)
        saveCertAndKey(certPEM: certPEM, keyPEM: keyPEM)

        return (cert, key)
    }

    /// openssl でサーバ向け CSR と秘密鍵を生成する。
    ///
    /// `generateSelfSignedCert` から `-x509` を除き、
    /// `-subj "/O=system:nodes/CN=system:node:<nodeName>"` + SAN を付与。
    ///
    /// - Parameters:
    ///   - ip: 証明書の SAN に含める主 IP アドレス。
    ///   - nodeName: ノード名。SAN の DNS エントリと CN に使用する。
    ///   - additionalDNSNames: 追加する DNS SAN エントリ(マルチノード時の他ノード名など)。
    ///     ADR-0023 N-12: apiserver が各 kubelet ポートへ TLS 接続する際の証明書検証に使う。
    private func generateCSR(ip: String, nodeName: String, additionalDNSNames: [String] = []) throws -> (csrPEM: String, keyPEM: String) {
        let tmpDir = FileManager.default.temporaryDirectory
        let keyPath = tmpDir.appendingPathComponent("kanata-kubelet-csr-key.pem").path
        let csrPath = tmpDir.appendingPathComponent("kanata-kubelet.csr").path

        // SAN エントリを構築する。nodeName は常に含め、追加 DNS 名を後ろに連結する。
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

    /// CertificateSigningRequest を apiserver に提出する。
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

    /// CSR POST body を組み立てる純粋関数。テスト可能。
    ///
    /// - Parameters:
    ///   - csrName: CSR リソース名
    ///   - csrPEM: openssl で生成した CSR PEM 文字列
    ///   - signerName: signerName フィールド(例: `kubernetes.io/kubelet-serving`)
    ///   - expirationSeconds: spec.expirationSeconds
    ///   - usages: spec.usages リスト
    /// - Returns: JSON シリアライズ済み `Data`
    static func buildCSRBody(
        csrName: String,
        csrPEM: String,
        signerName: String,
        expirationSeconds: Int,
        usages: [String]
    ) throws -> Data {
        // CSR PEM を base64 エンコードする(-----BEGIN CERTIFICATE REQUEST----- ブロックをそのまま)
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

    /// CSR が承認されて `status.certificate` が埋まるまで 2s 間隔でポーリングする。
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
               let certPEM = String(data: certData, encoding: .utf8) {
                return certPEM
            }

            try await Task.sleep(for: .seconds(2))
            elapsed += 2
        }

        throw CSRError.approvalTimeout(csrName: csrName)
    }

    /// cert/key を `<runDir>/kubelet-serving.{crt,key}` に保存する。
    /// key は 0600 で保護する。
    private func saveCertAndKey(certPEM: String, keyPEM: String) {
        let certPath = "\(runDir)/kubelet-serving.crt"
        let keyPath = "\(runDir)/kubelet-serving.key"
        do {
            try certPEM.write(toFile: certPath, atomically: true, encoding: .utf8)
            try keyPEM.write(toFile: keyPath, atomically: true, encoding: .utf8)
            // key は 0600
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
