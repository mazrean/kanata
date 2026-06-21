import Foundation
import Hummingbird
import HummingbirdCore
import HummingbirdTLS
import HummingbirdWebSocket
import HTTPTypes
import KanataCore
import Logging
import NIOCore
import NIOFoundationCompat
import NIOPosix
import NIOSSL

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
    /// 自己署名証明書の SAN に追加する DNS 名のリスト。
    /// マルチノード時に全ノード名を SAN に含めることで、apiserver が各 kubelet ポートへ
    /// TLS 接続する際の証明書検証をパスできるようにする(ADR-0023 N-9/N-12)。
    public let additionalDNSNames: [String]

    public init(
        host: String = "0.0.0.0",
        port: Int = 10250,
        certIP: String? = nil,
        certValidDays: Int = 3650,
        additionalDNSNames: [String] = []
    ) {
        self.host = host
        self.port = port
        self.certIP = certIP
        self.certValidDays = certValidDays
        self.additionalDNSNames = additionalDNSNames
    }
}

// MARK: - KubeletServer

/// `/healthz` エンドポイントと自己署名 TLS を持つ最小限の HTTPS サーバ。
///
/// M1: /healthz, /readyz
/// M4: /containerLogs/{ns}/{pod}/{container}
/// M5: /exec/{ns}/{pod}/{container}, /attach/{ns}/{pod}/{container} (WebSocket v5.channel.k8s.io)
public actor KubeletServer {
    private let config: KubeletServerConfig
    private let logger: Logger

    /// Pod (ns, name) → UID 解決。nil なら logs / exec エンドポイントは 404 を返す。
    private let podLogIndex: (any PodLogIndex)?

    /// shim ログファイルのベースディレクトリ。
    /// ログファイルパス: `<logsBaseDir>/pods/<uid>/logs/<container>.log`
    private let logsBaseDir: String?

    /// exec / attach セッションを shim に委譲するランナー。nil なら /exec, /attach は 503 を返す。
    private let execRunner: (any ExecRunner)?

    /// portforward で (ns, podName) → podIP を引く。nil なら /portForward は 503 を返す。
    private let portForwardIndex: (any PortForwardIndex)?

    /// ノード+コンテナメトリクスを収集する。nil なら /metrics/resource は 503 を返す。
    private let metricsProvider: (any MetricsProvider)?

    /// Bearer token を Kubernetes TokenReview API で検証する。
    /// nil の場合は認証を行わない(--auth-mode none / デフォルト。回帰防止)。
    private let tokenReviewer: (any TokenReviewer)?

    /// SubjectAccessReview API でリソース操作の認可を判定する。
    /// nil の場合は authenticated のみ確認(--auth-mode enforce = m9 互換)。
    private let accessReviewer: (any AccessReviewer)?

    /// Node 名。/metrics/resource の SAR で `name=<nodeName>` に使用。
    private let nodeName: String

    /// TLS serving cert ホルダー。
    /// nil の場合は generateSelfSignedCert を使う(--csr-mode off / デフォルト、回帰防止)。
    private let servingCertHolder: ServingCertHolder?

    /// mTLS client cert 検証に使う cluster CA 証明書(PEM バイト列)。
    /// nil の場合は client cert 検証を行わない(デフォルト、回帰防止)。
    /// M11: apiserver の client cert(CN=kube-apiserver-kubelet-client)を SAR に渡すために使用。
    /// kubeconfig の certificate-authority-data(base64 デコード後の PEM バイト列)を渡す。
    private let clusterCAPEMBytes: [UInt8]?

    public init(
        config: KubeletServerConfig = KubeletServerConfig(),
        logger: Logger,
        podLogIndex: (any PodLogIndex)? = nil,
        logsBaseDir: String? = nil,
        execRunner: (any ExecRunner)? = nil,
        portForwardIndex: (any PortForwardIndex)? = nil,
        metricsProvider: (any MetricsProvider)? = nil,
        tokenReviewer: (any TokenReviewer)? = nil,
        accessReviewer: (any AccessReviewer)? = nil,
        nodeName: String = "",
        servingCertHolder: ServingCertHolder? = nil,
        clusterCAPEMBytes: [UInt8]? = nil
    ) {
        self.config = config
        self.logger = logger
        self.podLogIndex = podLogIndex
        self.logsBaseDir = logsBaseDir
        self.execRunner = execRunner
        self.portForwardIndex = portForwardIndex
        self.metricsProvider = metricsProvider
        self.tokenReviewer = tokenReviewer
        self.accessReviewer = accessReviewer
        self.nodeName = nodeName
        self.servingCertHolder = servingCertHolder
        self.clusterCAPEMBytes = clusterCAPEMBytes
    }

    // MARK: - Public API

    /// サーバを起動する。ServiceLifecycle 管理下で runService() を呼ぶ。
    public func start() async throws {
        let ip = config.certIP ?? primaryIPv4Address() ?? "127.0.0.1"

        var tlsConfig: TLSConfiguration
        if let holder = servingCertHolder {
            // F3(CSR モード): ServingCertHolder から初期 cert を取り出し、
            // sslContextCallback で handshake ごとに最新 cert を供給する。
            // 自己署名生成をスキップ(renewal による TLS hot-swap が有効)。
            logger.info("KubeletServer TLS via ServingCertHolder (CSR mode)", metadata: ["ip": .string(ip)])
            // 初期 TLS 設定: holder の現在値で初期化し sslContextCallback で毎回上書き。
            let (initCert, initKey) = holder.currentCertAndKey()
            tlsConfig = TLSConfiguration.makeServerConfiguration(
                certificateChain: [.certificate(initCert)],
                privateKey: .privateKey(initKey)
            )
            tlsConfig.sslContextCallback = holder.sslContextCallback
        } else {
            // デフォルト(自己署名): --csr-mode off で回帰防止。
            // additionalDNSNames が指定されている場合は SAN に追加する(N-9/N-12: マルチノード対応)。
            let (cert, key) = try generateSelfSignedCert(
                ip: ip,
                additionalDNSNames: config.additionalDNSNames,
                validDays: config.certValidDays
            )
            logger.info(
                "KubeletServer TLS cert generated (self-signed)",
                metadata: [
                    "ip": .string(ip),
                    "additionalDNSNames": .string(config.additionalDNSNames.joined(separator: ",")),
                ]
            )
            tlsConfig = TLSConfiguration.makeServerConfiguration(
                certificateChain: [.certificate(cert)],
                privateKey: .privateKey(key)
            )
        }

        // M11 mTLS: cluster CA が注入されている場合は client cert を任意検証する。
        // optionalVerification = cert があれば検証、なければ素通し(後段で nil チェック)。
        // 回帰防止: clusterCAPEMBytes == nil のときは何も変えない。
        // clusterCAPEMBytes は kubeconfig の certificate-authority-data(PEM)を main.swift が渡す。
        var mtlsEnabled = false
        if let pemBytes = clusterCAPEMBytes {
            do {
                let caCerts = try NIOSSLCertificate.fromPEMBytes(pemBytes)
                if !caCerts.isEmpty {
                    tlsConfig.certificateVerification = .optionalVerification
                    tlsConfig.trustRoots = .certificates(caCerts)
                    mtlsEnabled = true
                    logger.info(
                        "KubeletServer mTLS enabled",
                        metadata: ["caCertCount": .string("\(caCerts.count)")]
                    )
                } else {
                    logger.warning("KubeletServer mTLS: CA PEM parsed but no certs found, mTLS disabled")
                }
            } catch {
                logger.warning(
                    "KubeletServer mTLS: CA PEM parse failed, mTLS disabled",
                    metadata: ["error": .string("\(error)")]
                )
            }
        } else {
            logger.info("KubeletServer mTLS: no cluster CA provided (clusterCAPEMBytes=nil), mTLS disabled")
        }

        let router = buildRouter()
        // M12 instrumentation: actor isolation 回避のため logger をローカルにキャプチャ。
        let captureLogger = logger

        // M5: WebSocket (exec/attach) と通常 HTTP (logs/healthz) を同一サーバで処理する。
        // M12 WS peer cert 修正: kubectl exec は HTTP とは別の TCP 接続で WS を張るため、
        // additionalChannelHandlers は WS 接続に適用されない。
        // → PeerCertCaptureTLSChannel を使い、TLS handshake 中に
        //   additionalPeerCertificateVerificationCallback で Channel ごとに peer cert を捕捉する。
        //   これは HTTP/WS 分岐より前(TLS レイヤー)で発火するため両接続をカバーできる。
        let wsChannelConfig = HTTP1WebSocketUpgradeChannel.Configuration(
            http1: HTTP1Channel.Configuration(additionalChannelHandlers: []),
            ws: WebSocketServerConfiguration(
                maxFrameSize: 16 * 1024 * 1024,
                autoPing: .disabled
            )
        )
        let wsResponder = router.buildResponder()
        let capturedTlsConfig = tlsConfig
        let serverBuilder = try HTTPServerBuilder { responder in
            let wsChannel = HTTP1WebSocketUpgradeChannel(
                responder: responder,
                webSocketResponder: wsResponder,
                configuration: wsChannelConfig
            )
            return try PeerCertCaptureTLSChannel(
                wsChannel,
                tlsConfiguration: capturedTlsConfig,
                logger: captureLogger
            )
        }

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

    private func buildRouter() -> Router<KubeletRequestContext> {
        let router = Router(context: KubeletRequestContext.self)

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
        let tokenReviewer = self.tokenReviewer
        let accessReviewer = self.accessReviewer
        // 認可 SAR の node name(nodes/proxy SAR で使用)
        let capturedNodeName = self.nodeName

        router.get("/containerLogs/{namespace}/{pod}/{container}") { request, context -> Response in
            // F5: Bearer token 認証 + SAR 認可
            // accessReviewer nil(enforce モード) → authenticated のみで通過(m9 互換)
            // 本物の kubelet と同じ認可モデル: kubectl logs → apiserver proxy → nodes/proxy get。
            // CN=kube-apiserver-kubelet-client の ClusterRole system:kubelet-api-admin は
            // nodes/proxy を許可するが pods/log は不可。M11 の pods/log 設計を訂正(M12)。
            let ns = context.parameters.get("namespace") ?? ""
            let podName = context.parameters.get("pod") ?? ""
            let logsAttrs = ResourceAttributesQuery(
                verb: "get",
                resource: "nodes",
                subresource: "proxy",
                name: capturedNodeName
            )
            let authDecision = await authorize(
                headers: request.headers,
                policy: .authorized(logsAttrs),
                reviewer: tokenReviewer,
                accessReviewer: accessReviewer,
                peerCertificate: context.peerCertificate,
                logger: context.logger
            )
            switch authDecision {
            case .allow:
                break
            case .unauthorized:
                return Response(
                    status: .unauthorized,
                    headers: [.wwwAuthenticate: "Bearer realm=\"kubelet\""],
                    body: .init(byteBuffer: .init(string: "Unauthorized\n"))
                )
            case .forbidden:
                return Response(
                    status: .forbidden,
                    body: .init(byteBuffer: .init(string: "Forbidden\n"))
                )
            }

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

        // M5: /exec/{namespace}/{pod}/{container} — WebSocket v5.channel.k8s.io
        // M5: /attach/{namespace}/{pod}/{container} — 同じブリッジを流用
        let execRunner = self.execRunner
        let podLogIndexForExec = self.podLogIndex
        // M11-A: exec/attach/portforward 認可に使う reviewer を capture する。
        // reviewer==nil(auth-mode none)では authorize が .allow を返すため素通し(回帰防止)。
        let wsTokenReviewer = self.tokenReviewer
        let wsAccessReviewer = self.accessReviewer

        // shouldUpgrade クロージャ: subprotocol 判定のみ(M5 元形式に戻す)。
        // M11-A 認可は onUpgrade 冒頭で行う。
        // Hummingbird の WebSocket upgrade パスでは throw が 400 に潰されるため
        // shouldUpgrade では throw しない(F1 実機検証で確認)。
        func shouldUpgradeExec(request: Request, context: some RequestContext) -> RouterShouldUpgrade {
            let protocols = request.headers[.secWebSocketProtocol]?
                .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
            if protocols.contains("v5.channel.k8s.io") {
                return .upgrade(HTTPFields([
                    HTTPField(name: .secWebSocketProtocol, value: "v5.channel.k8s.io"),
                ]))
            }
            context.logger.warning(
                "exec/attach: unsupported subprotocol",
                metadata: ["protocols": .string(protocols.joined(separator: ","))]
            )
            return .dontUpgrade
        }

        func onUpgradeExec(
            inbound: WebSocketInboundStream, outbound: WebSocketOutboundWriter,
            context: WebSocketRouterContext<KubeletRequestContext>
        ) async {
            // path パターン: /{verb}/{namespace}/{pod}/{container}
            // URI から直接パスコンポーネントを分解する
            let components = context.request.uri.path.split(separator: "/", omittingEmptySubsequences: true)
            // components[0]=verb, [1]=ns, [2]=pod, [3]=container
            let ns = components.count > 1 ? String(components[1]) : ""
            let podName = components.count > 2 ? String(components[2]) : ""
            let containerName = components.count > 3 ? String(components[3]) : ""

            context.logger.info(
                "exec/attach WebSocket",
                metadata: [
                    "ns": .string(ns), "pod": .string(podName),
                    "container": .string(containerName),
                ]
            )

            // M11-A: onUpgrade 冒頭で認可チェック。
            // 認可エラー → ch3(metav1.Status)に Failure を書いて Close → return。
            // reviewer==nil(auth-mode none)では .allow が返るため素通し(回帰防止)。
            // M11 mTLS: peer cert(apiserver client cert)が提示された場合は CN/O を SAR に渡す。
            let execAttrs = websocketAttrs(nodeName: capturedNodeName)
            let execDecision = await authorize(
                headers: context.request.headers,
                policy: .authorized(execAttrs),
                reviewer: wsTokenReviewer,
                accessReviewer: wsAccessReviewer,
                peerCertificate: context.requestContext.peerCertificate,
                logger: context.logger
            )
            switch execDecision {
            case .unauthorized:
                if let f = try? WebSocketCodec.statusFrame(.unauthorized) {
                    try? await outbound.write(.binary(ByteBuffer(bytes: Array(f))))
                }
                return
            case .forbidden:
                if let f = try? WebSocketCodec.statusFrame(.forbidden) {
                    try? await outbound.write(.binary(ByteBuffer(bytes: Array(f))))
                }
                return
            case .allow:
                break
            }

            guard let index = podLogIndexForExec else {
                let errFrame = try? WebSocketCodec.statusFrame(.nonZeroExit(1))
                if let f = errFrame { try? await outbound.write(.binary(ByteBuffer(bytes: Array(f)))) }
                return
            }
            guard let uid = await index.podUID(namespace: ns, name: podName) else {
                context.logger.warning("exec: pod not found",
                                       metadata: ["ns": .string(ns), "pod": .string(podName)])
                let errFrame = try? WebSocketCodec.statusFrame(.nonZeroExit(1))
                if let f = errFrame { try? await outbound.write(.binary(ByteBuffer(bytes: Array(f)))) }
                return
            }
            guard let runner = execRunner else {
                let errFrame = try? WebSocketCodec.statusFrame(.nonZeroExit(1))
                if let f = errFrame { try? await outbound.write(.binary(ByteBuffer(bytes: Array(f)))) }
                return
            }

            let params = parseExecQuery(context.request, containerName: containerName)
            do {
                try await runExecBridge(
                    uid: uid, params: params,
                    runner: runner,
                    inbound: inbound, outbound: outbound,
                    logger: context.logger
                )
            } catch {
                context.logger.error("exec bridge error", metadata: ["error": .string("\(error)")])
            }
        }

        router.ws("/exec/{namespace}/{pod}/{container}",
                  shouldUpgrade: shouldUpgradeExec,
                  onUpgrade: onUpgradeExec)

        // M5: /attach — stdout/stderr は CRI ログ tail で実装。
        // stdin は vminitd に PID1 stdin 再接続 API がないため非対応 (ADR-M5-attach)。
        let podLogIndexForAttach = self.podLogIndex
        let logsDirForAttach = self.logsBaseDir

        func onUpgradeAttach(
            inbound: WebSocketInboundStream, outbound: WebSocketOutboundWriter,
            context: WebSocketRouterContext<KubeletRequestContext>
        ) async {
            let components = context.request.uri.path.split(separator: "/", omittingEmptySubsequences: true)
            let ns            = components.count > 1 ? String(components[1]) : ""
            let podName       = components.count > 2 ? String(components[2]) : ""
            let containerName = components.count > 3 ? String(components[3]) : ""

            context.logger.info(
                "attach WebSocket",
                metadata: [
                    "ns": .string(ns), "pod": .string(podName),
                    "container": .string(containerName),
                ]
            )

            // M11-A: onUpgrade 冒頭で認可チェック。
            // M11 mTLS: peer cert(apiserver client cert)が提示された場合は CN/O を SAR に渡す。
            let attachAttrs = websocketAttrs(nodeName: capturedNodeName)
            let attachDecision = await authorize(
                headers: context.request.headers,
                policy: .authorized(attachAttrs),
                reviewer: wsTokenReviewer,
                accessReviewer: wsAccessReviewer,
                peerCertificate: context.requestContext.peerCertificate,
                logger: context.logger
            )
            switch attachDecision {
            case .unauthorized:
                if let f = try? WebSocketCodec.statusFrame(.unauthorized) {
                    try? await outbound.write(.binary(ByteBuffer(bytes: Array(f))))
                }
                return
            case .forbidden:
                if let f = try? WebSocketCodec.statusFrame(.forbidden) {
                    try? await outbound.write(.binary(ByteBuffer(bytes: Array(f))))
                }
                return
            case .allow:
                break
            }

            guard let index = podLogIndexForAttach else {
                let f = try? WebSocketCodec.statusFrame(.nonZeroExit(1))
                if let f { try? await outbound.write(.binary(ByteBuffer(bytes: Array(f)))) }
                return
            }
            guard let uid = await index.podUID(namespace: ns, name: podName) else {
                context.logger.warning("attach: pod not found",
                                       metadata: ["ns": .string(ns), "pod": .string(podName)])
                let f = try? WebSocketCodec.statusFrame(.nonZeroExit(1))
                if let f { try? await outbound.write(.binary(ByteBuffer(bytes: Array(f)))) }
                return
            }
            guard let baseDir = logsDirForAttach else {
                context.logger.warning("attach: logsBaseDir not configured")
                let f = try? WebSocketCodec.statusFrame(.nonZeroExit(1))
                if let f { try? await outbound.write(.binary(ByteBuffer(bytes: Array(f)))) }
                return
            }

            // クエリパラメータから stdout/stderr を取得
            let qp = context.request.uri.queryParameters
            let wantStdout = qp.get("stdout") != "false" && qp.get("stdout") != "0"
            let wantStderr = qp.get("stderr") != "false" && qp.get("stderr") != "0"

            await runAttachBridge(
                uid: uid,
                containerName: containerName,
                logsBaseDir: baseDir,
                stdout: wantStdout,
                stderr: wantStderr,
                inbound: inbound,
                outbound: outbound,
                logger: context.logger
            )
        }

        router.ws("/attach/{namespace}/{pod}/{container}",
                  shouldUpgrade: shouldUpgradeExec,
                  onUpgrade: onUpgradeAttach)

        // F3: /metrics/resource — Prometheus テキスト形式でノード+コンテナメトリクスを返す
        // metrics-server は --kubelet-insecure-tls + SA token で読む。
        // F5: Bearer token 認証 + SAR(nodes/metrics get name=<nodeName>)認可。
        // accessReviewer nil(enforce モード) → authenticated のみで通過(m9 互換)。
        let metricsProvider = self.metricsProvider
        router.get("/metrics/resource") { request, context -> Response in
            let metricsAttrs = ResourceAttributesQuery(
                verb: "get",
                resource: "nodes",
                subresource: "metrics",
                name: capturedNodeName
            )
            let authDecision = await authorize(
                headers: request.headers,
                policy: .authorized(metricsAttrs),
                reviewer: tokenReviewer,
                accessReviewer: accessReviewer,
                peerCertificate: context.peerCertificate,
                logger: context.logger
            )
            switch authDecision {
            case .allow:
                break
            case .unauthorized:
                return Response(
                    status: .unauthorized,
                    headers: [.wwwAuthenticate: "Bearer realm=\"kubelet\""],
                    body: .init(byteBuffer: .init(string: "Unauthorized\n"))
                )
            case .forbidden:
                return Response(
                    status: .forbidden,
                    body: .init(byteBuffer: .init(string: "Forbidden\n"))
                )
            }

            guard let provider = metricsProvider else {
                return Response(
                    status: .serviceUnavailable,
                    body: .init(byteBuffer: .init(string: "metrics provider not available\n"))
                )
            }
            let snapshot = await provider.collectMetrics()
            let body = ResourceMetrics.render(snapshot: snapshot)
            return Response(
                status: .ok,
                headers: [.contentType: "text/plain; version=0.0.4"],
                body: .init(byteBuffer: .init(string: body))
            )
        }

        // M5: /portForward/{namespace}/{pod} — SPDY/3.1+portforward.k8s.io over WebSocket
        // kubectl はパスに /{containerPort} を付けないことがある。
        // 実際には /portForward/{ns}/{pod} または /portForward/{ns}/{pod}/{port} の両形式が来る。
        let portForwardIdx = self.portForwardIndex

        // shouldUpgradePF: subprotocol 判定のみ(M5 元形式)。認可は onUpgradePF 冒頭で行う。
        func shouldUpgradePF(request: Request, context: some RequestContext) -> RouterShouldUpgrade {
            let protocols = request.headers[.secWebSocketProtocol]?
                .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
            // SPDY/3.1+portforward.k8s.io
            if protocols.contains("SPDY/3.1+portforward.k8s.io") {
                return .upgrade(HTTPFields([
                    HTTPField(name: .secWebSocketProtocol, value: "SPDY/3.1+portforward.k8s.io"),
                ]))
            }
            return .dontUpgrade
        }

        func onUpgradePF(
            inbound: WebSocketInboundStream, outbound: WebSocketOutboundWriter,
            context: WebSocketRouterContext<KubeletRequestContext>
        ) async {
            let comps = context.request.uri.path.split(separator: "/", omittingEmptySubsequences: true)
            // /portForward/{ns}/{pod} → comps[0]=portForward, [1]=ns, [2]=pod
            let ns      = comps.count > 1 ? String(comps[1]) : ""
            let podName = comps.count > 2 ? String(comps[2]) : ""

            context.logger.info(
                "portforward WebSocket",
                metadata: ["ns": .string(ns), "pod": .string(podName)]
            )

            // M11-A: onUpgrade 冒頭で認可チェック。
            // portforward は ch3(metav1.Status)ではなく WebSocket close で通知する
            // (SPDY/3.1+portforward.k8s.io は ch3 status フォーマットを使わない)。
            // 認可エラー時は即 return(upgrade 済みなので接続は切れる)。
            let pfAttrs = websocketAttrs(nodeName: capturedNodeName)
            let pfDecision = await authorize(
                headers: context.request.headers,
                policy: .authorized(pfAttrs),
                reviewer: wsTokenReviewer,
                accessReviewer: wsAccessReviewer,
                peerCertificate: context.requestContext.peerCertificate,
                logger: context.logger
            )
            guard pfDecision == .allow else {
                context.logger.warning(
                    "portforward: authorization denied",
                    metadata: ["ns": .string(ns), "pod": .string(podName), "decision": .string("\(pfDecision)")]
                )
                return
            }

            guard let pfIndex = portForwardIdx else {
                context.logger.warning("portforward: no PortForwardIndex configured")
                return
            }
            guard let podIP = await pfIndex.podIP(namespace: ns, name: podName) else {
                context.logger.warning("portforward: pod not found",
                                       metadata: ["ns": .string(ns), "pod": .string(podName)])
                return
            }

            await runPortForwardBridge(
                podIP: podIP,
                inbound: inbound,
                outbound: outbound,
                logger: context.logger
            )
        }

        router.ws("/portForward/{namespace}/{pod}",
                  shouldUpgrade: shouldUpgradePF,
                  onUpgrade: onUpgradePF)
        router.ws("/portForward/{namespace}/{pod}/{port}",
                  shouldUpgrade: shouldUpgradePF,
                  onUpgrade: onUpgradePF)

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

// MARK: - WebSocket 認可ヘルパー (M11-A, M12 修正)

/// exec/attach/portforward の WebSocket upgrade で使う `ResourceAttributesQuery` を組み立てる。
///
/// 本物の kubelet と同じ認可モデル:
///   kubectl exec/attach/pf → apiserver → nodes/proxy get(kubelet endpoint)
/// CN=kube-apiserver-kubelet-client の ClusterRole system:kubelet-api-admin は
/// nodes/proxy を許可しているが pods/exec・pods/attach 等は不可。
/// M11 の pods/<sub> create 設計を nodes/proxy get に訂正(M12)。
///
/// テスト可能な純粋関数として切り出す。
func websocketAttrs(nodeName: String) -> ResourceAttributesQuery {
    ResourceAttributesQuery(
        verb: "get",
        resource: "nodes",
        subresource: "proxy",
        name: nodeName
    )
}

// MARK: - Exec query parsing

/// HTTP/WebSocket リクエストから `ExecParams` を構築する。
/// kubectl exec は query string で command を繰り返しキーとして渡す。
/// S3 と同じ formDecode を使う。
func formDecode(_ s: Substring) -> String {
    let plusReplaced = s.replacingOccurrences(of: "+", with: "%20")
    return plusReplaced.removingPercentEncoding ?? String(s)
}

func parseExecQuery(_ request: Request, containerName: String) -> ExecParams {
    let qp = request.uri.queryParameters
    var commands: [String] = []
    var tty = false
    var stdin = true
    var stdout = true
    var stderr = true

    for (key, value) in qp {
        switch key {
        case "command": commands.append(formDecode(value))
        case "tty":     tty    = value == "true" || value == "1"
        case "stdin":   stdin  = value != "false" && value != "0"
        case "stdout":  stdout = value != "false" && value != "0"
        case "stderr":  stderr = value != "false" && value != "0"
        default: break
        }
    }
    if commands.isEmpty { commands = ["/bin/sh"] }

    return ExecParams(
        containerName: containerName,
        command: commands,
        tty: tty,
        stdin: stdin,
        stdout: stdout,
        stderr: stderr
    )
}

// MARK: - Exec bridge

/// v5.channel.k8s.io WebSocket ↔ shim Exec ストリーム のブリッジ。
///
/// 上り (WebSocket → shim):
///   ch0(stdin) → ExecClientEvent.stdin
///   ch4(resize) → ExecClientEvent.resize
///   ch255(StreamClose stdin) → ExecClientEvent.stdinClose
///
/// 下り (shim → WebSocket):
///   ExecServerEvent.stdout → ch1
///   ExecServerEvent.stderr → ch2
///   ExecServerEvent.exitCode → ch3 (metav1.Status)
///
/// クライアント切断時は ExecSession.cancel() でプロセスを kill する。
private func runExecBridge(
    uid: String,
    params: ExecParams,
    runner: any ExecRunner,
    inbound: WebSocketInboundStream,
    outbound: WebSocketOutboundWriter,
    logger: Logger
) async throws {
    guard let session = try await runner.startExec(podUID: uid, params: params) else {
        logger.warning("exec: shim not found", metadata: ["uid": .string(uid)])
        let errFrame = try WebSocketCodec.statusFrame(.nonZeroExit(1))
        try? await outbound.write(.binary(ByteBuffer(bytes: Array(errFrame))))
        return
    }

    logger.info(
        "exec bridge started",
        metadata: [
            "uid": .string(uid),
            "cmd": .string(params.command.joined(separator: " ")),
            "tty": .stringConvertible(params.tty),
        ]
    )

    // 上り: WebSocket → shim (別 Task で並行受信)
    let inboundTask = Task {
        do {
            for try await msg in inbound {
                guard msg.opcode == .binary else { continue }
                let data = Data(buffer: msg.data)
                guard let (channel, payload) = WebSocketCodec.decode(frame: data) else { continue }
                switch channel {
                case .stdin:
                    await session.send(.stdin(payload))
                case .resize:
                    if let event = try? JSONDecoder().decode(ResizeEvent.self, from: payload) {
                        await session.send(.resize(rows: UInt32(event.Height), cols: UInt32(event.Width)))
                    }
                case .streamClose:
                    if payload.first == K8sChannel.stdin.rawValue {
                        await session.send(.stdinClose)
                    }
                default: break
                }
            }
        } catch {
            // クライアント切断
        }
        await session.cancel()
    }

    defer { inboundTask.cancel() }

    // 下り: shim → WebSocket
    for await event in session.serverEvents {
        switch event {
        case .stdout(let data):
            let frame = WebSocketCodec.encode(channel: .stdout, payload: data)
            try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
        case .stderr(let data):
            let frame = WebSocketCodec.encode(channel: .stderr, payload: data)
            try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
        case .exitCode(let code):
            let statusFrame = try WebSocketCodec.statusFrame(
                code == 0 ? .success : .nonZeroExit(code)
            )
            try? await outbound.write(.binary(ByteBuffer(bytes: Array(statusFrame))))
            logger.info(
                "exec bridge done",
                metadata: ["uid": .string(uid), "exitCode": .stringConvertible(code)]
            )
            return
        }
    }
}

// MARK: - Self-signed certificate generation

/// openssl コマンドで自己署名証明書を生成して返す。
///
/// - Parameters:
///   - ip: 証明書の SAN に含める主 IP アドレス。
///   - additionalDNSNames: 追加する DNS SAN エントリ(マルチノード時の全ノード名など)。
///   - validDays: 証明書の有効日数。
func generateSelfSignedCert(
    ip: String,
    additionalDNSNames: [String] = [],
    validDays: Int = 3650
) throws -> (cert: NIOSSLCertificate, key: NIOSSLPrivateKey) {
    // UUID を使ってユニークな一時ファイル名を生成する。
    // swift-testing は並行実行するため固定名だと複数テストが同じファイルに
    // 書き込んで cert/key が不整合になる(flaky 原因)。
    let tmpDir = FileManager.default.temporaryDirectory
    let unique = UUID().uuidString
    let keyPath  = tmpDir.appendingPathComponent("kanata-kubelet-key-\(unique).pem").path
    let certPath = tmpDir.appendingPathComponent("kanata-kubelet-cert-\(unique).pem").path

    // cert/key を読み込んだ後に一時ファイルを削除する。
    defer {
        try? FileManager.default.removeItem(atPath: keyPath)
        try? FileManager.default.removeItem(atPath: certPath)
    }

    // SAN エントリを構築する。追加 DNS 名は先頭 DNS: を付与して連結する。
    var sanParts = ["IP:\(ip)", "IP:127.0.0.1"]
    for dns in additionalDNSNames where !dns.isEmpty {
        sanParts.append("DNS:\(dns)")
    }
    let san = sanParts.joined(separator: ",")

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    proc.arguments = [
        "req", "-x509", "-newkey", "rsa:2048",
        "-keyout", keyPath, "-out", certPath,
        "-days", "\(validDays)", "-nodes",
        "-subj", "/CN=kanata-kubelet",
        "-addext", "subjectAltName=\(san)",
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
