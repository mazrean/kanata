import Foundation
import Hummingbird
import HummingbirdCore
import HummingbirdTLS
import KanataCore
import Logging

// MARK: - KubeletServerConfig

/// KubeletServer の起動設定。
public struct KubeletServerConfig: Sendable {
    /// バインドホスト(デフォルト: 0.0.0.0)
    public let host: String
    /// バインドポート(デフォルト: 10250)
    public let port: Int
    /// 証明書の SAN に含める IP アドレス。nil の場合は en0/en1 から自動取得
    public let certIP: String?
    /// 証明書の有効日数
    public let certValidDays: Int

    public init(
        host: String = "0.0.0.0",
        port: Int = 10250,
        certIP: String? = nil,
        certValidDays: Int = 3650
    ) {
        self.host = host
        self.port = port
        self.certIP = certIP
        self.certValidDays = certValidDays
    }
}

// MARK: - KubeletServer

/// `/healthz` エンドポイントと自己署名 TLS を持つ最小限の HTTPS サーバ。
///
/// M1 では exec/attach は未実装。WebSocket exec は M2 以降で KubeletServer に追加する。
public actor KubeletServer {
    private let config: KubeletServerConfig
    private let logger: Logger

    public init(config: KubeletServerConfig = KubeletServerConfig(), logger: Logger) {
        self.config = config
        self.logger = logger
    }

    // MARK: - Public API

    /// サーバを起動する。ServiceLifecycle 管理下で runService() を呼ぶ。
    public func start() async throws {
        let ip = config.certIP ?? primaryIPv4Address() ?? "127.0.0.1"
        let (cert, key) = try generateSelfSignedCert(ip: ip, validDays: config.certValidDays)
        logger.info("KubeletServer TLS cert generated", metadata: ["ip": .string(ip)])

        let tlsConfig = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(cert)],
            privateKey: .privateKey(key)
        )

        let router = buildRouter()
        let serverBuilder = try HTTPServerBuilder.tls(.http1(), tlsConfiguration: tlsConfig)

        let app = Application(
            router: router,
            server: serverBuilder,
            configuration: .init(address: .hostname(config.host, port: config.port)),
            logger: logger
        )

        logger.info(
            "KubeletServer starting",
            metadata: [
                "host": .string(config.host),
                "port": .stringConvertible(config.port),
            ]
        )
        try await app.runService()
    }

    // MARK: - Router

    private func buildRouter() -> Router<BasicRequestContext> {
        let router = Router(context: BasicRequestContext.self)

        router.get("/healthz") { _, _ -> String in
            "ok"
        }

        router.get("/readyz") { _, _ -> String in
            "ok"
        }

        return router
    }
}

// MARK: - Self-signed certificate generation

/// openssl コマンドで自己署名証明書を生成して返す。
func generateSelfSignedCert(
    ip: String,
    validDays: Int = 3650
) throws -> (cert: NIOSSLCertificate, key: NIOSSLPrivateKey) {
    let tmpDir = FileManager.default.temporaryDirectory
    let keyPath = tmpDir.appendingPathComponent("kanata-kubelet-key.pem").path
    let certPath = tmpDir.appendingPathComponent("kanata-kubelet-cert.pem").path

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    proc.arguments = [
        "req", "-x509", "-newkey", "rsa:2048",
        "-keyout", keyPath, "-out", certPath,
        "-days", "\(validDays)", "-nodes",
        "-subj", "/CN=kanata-kubelet",
        "-addext", "subjectAltName=IP:\(ip),IP:127.0.0.1",
    ]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    try proc.run()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0 else {
        throw KubeletServerError.certGenerationFailed(exitCode: proc.terminationStatus)
    }

    let certs = try NIOSSLCertificate.fromPEMFile(certPath)
    guard let cert = certs.first else {
        throw KubeletServerError.certGenerationFailed(exitCode: -1)
    }
    let key = try NIOSSLPrivateKey(file: keyPath, format: .pem)
    return (cert, key)
}

// MARK: - KubeletServerError

public enum KubeletServerError: Error, CustomStringConvertible {
    case certGenerationFailed(exitCode: Int32)

    public var description: String {
        switch self {
        case .certGenerationFailed(let code):
            return "openssl self-signed cert generation failed (exit \(code))"
        }
    }
}
