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
/// M1: /healthz, /readyz
/// M4: /containerLogs/{ns}/{pod}/{container}
public actor KubeletServer {
    private let config: KubeletServerConfig
    private let logger: Logger

    /// Pod (ns, name) → UID 解決。nil なら logs エンドポイントは 404 を返す。
    private let podLogIndex: (any PodLogIndex)?

    /// shim ログファイルのベースディレクトリ。
    /// ログファイルパス: `<logsBaseDir>/pods/<uid>/logs/<container>.log`
    private let logsBaseDir: String?

    public init(
        config: KubeletServerConfig = KubeletServerConfig(),
        logger: Logger,
        podLogIndex: (any PodLogIndex)? = nil,
        logsBaseDir: String? = nil
    ) {
        self.config = config
        self.logger = logger
        self.podLogIndex = podLogIndex
        self.logsBaseDir = logsBaseDir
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

        // M4: /containerLogs/{namespace}/{pod}/{container}
        // kubectl は GET /containerLogs/{ns}/{pod}/{container}?follow=&tailLines=&... を送る
        let podLogIndex = self.podLogIndex
        let logsBaseDir = self.logsBaseDir
        let logger = self.logger

        router.get("/containerLogs/{namespace}/{pod}/{container}") { request, context -> Response in
            let ns = context.parameters.get("namespace") ?? ""
            let podName = context.parameters.get("pod") ?? ""
            let containerName = context.parameters.get("container") ?? ""

            // クエリパラメータ解析
            let query = parseLogsQuery(request)

            logger.debug(
                "containerLogs request",
                metadata: [
                    "ns": .string(ns), "pod": .string(podName),
                    "container": .string(containerName),
                    "follow": .stringConvertible(query.follow),
                    "tailLines": .string(query.tailLines.map { "\($0)" } ?? "nil"),
                ]
            )

            // パス解決: (ns, podName) → UID
            guard let index = podLogIndex else {
                return Response(status: .serviceUnavailable, body: .init(byteBuffer: .init(string: "log index not available\n")))
            }
            guard let uid = await index.podUID(namespace: ns, name: podName) else {
                return Response(status: .notFound, body: .init(byteBuffer: .init(string: "pod not found: \(ns)/\(podName)\n")))
            }
            guard let baseDir = logsBaseDir else {
                return Response(status: .serviceUnavailable, body: .init(byteBuffer: .init(string: "logs base dir not configured\n")))
            }

            let logFilePath = "\(baseDir)/pods/\(uid)/logs/\(containerName).log"

            // previous フラグ: M4 では未実装(ローテート旧世代があれば返す、なければ 404)
            if query.previous {
                let prevPath = "\(logFilePath).1"
                if !FileManager.default.fileExists(atPath: prevPath) {
                    return Response(status: .notFound, body: .init(byteBuffer: .init(string: "previous log not found\n")))
                }
                // 旧世代がある場合は通常読み込みで返す(follow 不可)
                let prevQuery = ContainerLogsQuery(
                    tailLines: query.tailLines,
                    sinceSeconds: query.sinceSeconds,
                    sinceTime: query.sinceTime,
                    timestamps: query.timestamps,
                    previous: false,
                    limitBytes: query.limitBytes,
                    follow: false
                )
                let reader = LogReader(logFilePath: prevPath, logger: logger)
                let lines: [String]
                do {
                    lines = try reader.readAll(query: prevQuery)
                } catch {
                    logger.warning("containerLogs: read previous failed", metadata: ["error": .string("\(error)")])
                    return Response(status: .internalServerError, body: .init(byteBuffer: .init(string: "read error\n")))
                }
                let body = lines.joined()
                return Response(
                    status: .ok,
                    headers: [.contentType: "text/plain; charset=utf-8"],
                    body: .init(byteBuffer: .init(string: body))
                )
            }

            // ログファイルの存在確認
            guard FileManager.default.fileExists(atPath: logFilePath) else {
                return Response(status: .notFound, body: .init(byteBuffer: .init(string: "log file not found: \(containerName)\n")))
            }

            let reader = LogReader(logFilePath: logFilePath, logger: logger)

            // non-follow: 全行を一括返却
            if !query.follow {
                let lines: [String]
                do {
                    lines = try reader.readAll(query: query)
                } catch {
                    logger.warning("containerLogs: read failed", metadata: ["error": .string("\(error)")])
                    return Response(status: .internalServerError, body: .init(byteBuffer: .init(string: "read error\n")))
                }
                let body = lines.joined()
                return Response(
                    status: .ok,
                    headers: [.contentType: "text/plain; charset=utf-8"],
                    body: .init(byteBuffer: .init(string: body))
                )
            }

            // follow: chunked streaming
            // Hummingbird の AsyncSequence body を使ってストリーミングする
            let logStream = reader.stream(query: query)
            let responseBody = ResponseBody { writer in
                for await line in logStream {
                    try await writer.write(ByteBuffer(string: line))
                }
            }
            return Response(
                status: .ok,
                headers: [
                    .contentType: "text/plain; charset=utf-8",
                    .transferEncoding: "chunked",
                ],
                body: responseBody
            )
        }

        return router
    }
}

// MARK: - Query parsing

/// HTTP リクエストから `ContainerLogsQuery` を構築する。
private func parseLogsQuery(_ request: Request) -> ContainerLogsQuery {
    let qp = request.uri.queryParameters

    let tailLines: Int? = qp.get("tailLines").flatMap { Int($0) }
    let sinceSeconds: Double? = qp.get("sinceSeconds").flatMap { Double($0) }
    let sinceTime: Date? = qp.get("sinceTime").flatMap { s in
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s) ?? ISO8601DateFormatter().date(from: s)
    }
    let timestamps = qp.get("timestamps") == "true" || qp.get("timestamps") == "1"
    let previous = qp.get("previous") == "true" || qp.get("previous") == "1"
    let limitBytes: Int? = qp.get("limitBytes").flatMap { Int($0) }
    let follow = qp.get("follow") == "true" || qp.get("follow") == "1"

    return ContainerLogsQuery(
        tailLines: tailLines,
        sinceSeconds: sinceSeconds,
        sinceTime: sinceTime,
        timestamps: timestamps,
        previous: previous,
        limitBytes: limitBytes,
        follow: follow
    )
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
