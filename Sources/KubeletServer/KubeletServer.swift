import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdCore
import HummingbirdTLS
import HummingbirdWebSocket
import KanataCore
import Logging
import NIOCore
import NIOFoundationCompat
import NIOPosix
import NIOSSL

// MARK: - KubeletServerConfig

/// Startup configuration for KubeletServer.
public struct KubeletServerConfig: Sendable {
    /// Bind host (default: 0.0.0.0)
    public let host: String
    /// Bind port (default: 10250)
    public let port: Int
    /// IP address to include in the certificate SAN. If nil, auto-detected from en0/en1.
    public let certIP: String?
    /// Number of days the certificate is valid.
    public let certValidDays: Int
    /// List of DNS names to add to the self-signed certificate SAN.
    /// Including all node names in the SAN for multi-node setups allows the apiserver to pass
    /// TLS certificate verification when connecting to each kubelet port (ADR-0023 N-9/N-12).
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

/// Minimal HTTPS server with a `/healthz` endpoint and self-signed TLS.
///
/// M1: /healthz, /readyz
/// M4: /containerLogs/{ns}/{pod}/{container}
/// M5: /exec/{ns}/{pod}/{container}, /attach/{ns}/{pod}/{container} (WebSocket v5.channel.k8s.io)
public actor KubeletServer {
    private let config: KubeletServerConfig
    private let logger: Logger

    /// Resolves Pod (ns, name) → UID. If nil, the logs/exec endpoints return 404.
    private let podLogIndex: (any PodLogIndex)?

    /// Base directory for shim log files.
    /// Log file path: `<logsBaseDir>/pods/<uid>/logs/<container>.log`
    private let logsBaseDir: String?

    /// Runner that delegates exec/attach sessions to the shim. If nil, /exec and /attach return 503.
    private let execRunner: (any ExecRunner)?

    /// Resolves (ns, podName) → podIP for port-forward. If nil, /portForward returns 503.
    private let portForwardIndex: (any PortForwardIndex)?

    /// Resolves (ns, podName) → (uid, containerName) for exec-relay port-forward.
    /// When non-nil, port-forward uses the in-VM exec tunnel (kanata-probe portforward)
    /// instead of a direct host→podIP TCP dial. Takes precedence over portForwardIndex.
    private let portForwardRunner: (any PortForwardRunner)?

    /// Collects node and container metrics. If nil, /metrics/resource returns 503.
    private let metricsProvider: (any MetricsProvider)?

    /// Validates Bearer tokens via the Kubernetes TokenReview API.
    /// If nil, authentication is skipped (--auth-mode none / default; regression guard).
    private let tokenReviewer: (any TokenReviewer)?

    /// Determines resource operation authorization via the SubjectAccessReview API.
    /// If nil, only the authenticated check is performed (--auth-mode enforce = m9 compatible).
    private let accessReviewer: (any AccessReviewer)?

    /// Node name. Used as `name=<nodeName>` in the SAR for /metrics/resource.
    private let nodeName: String

    /// TLS serving cert holder.
    /// If nil, generateSelfSignedCert is used (--csr-mode off / default; regression guard).
    private let servingCertHolder: ServingCertHolder?

    /// Cluster CA certificate (PEM bytes) used to verify mTLS client certs.
    /// If nil, client cert verification is skipped (default; regression guard).
    /// M11: used to pass the apiserver client cert (CN=kube-apiserver-kubelet-client) to SAR.
    /// Pass the certificate-authority-data from kubeconfig (base64-decoded PEM bytes).
    private let clusterCAPEMBytes: [UInt8]?

    public init(
        config: KubeletServerConfig = KubeletServerConfig(),
        logger: Logger,
        podLogIndex: (any PodLogIndex)? = nil,
        logsBaseDir: String? = nil,
        execRunner: (any ExecRunner)? = nil,
        portForwardIndex: (any PortForwardIndex)? = nil,
        portForwardRunner: (any PortForwardRunner)? = nil,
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
        self.portForwardRunner = portForwardRunner
        self.metricsProvider = metricsProvider
        self.tokenReviewer = tokenReviewer
        self.accessReviewer = accessReviewer
        self.nodeName = nodeName
        self.servingCertHolder = servingCertHolder
        self.clusterCAPEMBytes = clusterCAPEMBytes
    }

    // MARK: - Public API

    /// Starts the server. Calls runService() under ServiceLifecycle management.
    public func start() async throws {
        let ip = config.certIP ?? primaryIPv4Address() ?? "127.0.0.1"

        var tlsConfig: TLSConfiguration
        if let holder = servingCertHolder {
            // F3 (CSR mode): Retrieves the initial cert from ServingCertHolder and
            // supplies the latest cert on each handshake via sslContextCallback.
            // Skips self-signed cert generation (TLS hot-swap via renewal is active).
            logger.info("KubeletServer TLS via ServingCertHolder (CSR mode)", metadata: ["ip": .string(ip)])
            // Initial TLS configuration: initialized with the holder's current value;
            // sslContextCallback overrides it on each handshake.
            let (initCert, initKey) = holder.currentCertAndKey()
            tlsConfig = TLSConfiguration.makeServerConfiguration(
                certificateChain: [.certificate(initCert)],
                privateKey: .privateKey(initKey)
            )
            tlsConfig.sslContextCallback = holder.sslContextCallback
        } else {
            // Default (self-signed): regression guard for --csr-mode off.
            // If additionalDNSNames are specified, they are added to the SAN (N-9/N-12: multi-node support).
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

        // M11 mTLS: if a cluster CA is injected, client certs are verified optionally.
        // optionalVerification = verify if a cert is present, pass through otherwise (nil check downstream).
        // Regression guard: leave TLS config unchanged when clusterCAPEMBytes == nil.
        // clusterCAPEMBytes is the certificate-authority-data (PEM) from kubeconfig, passed by main.swift.
        if let pemBytes = clusterCAPEMBytes {
            do {
                let caCerts = try NIOSSLCertificate.fromPEMBytes(pemBytes)
                if !caCerts.isEmpty {
                    tlsConfig.certificateVerification = .optionalVerification
                    tlsConfig.trustRoots = .certificates(caCerts)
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
        // M12 instrumentation: capture logger locally to work around actor isolation.
        let captureLogger = logger

        // M5: WebSocket (exec/attach) and regular HTTP (logs/healthz) are served on the same server.
        // M12 WS peer cert fix: kubectl exec opens a separate TCP connection for WebSocket,
        // so additionalChannelHandlers are not applied to WS connections.
        // → Use PeerCertCaptureTLSChannel to capture the peer cert per Channel during the
        //   TLS handshake via additionalPeerCertificateVerificationCallback.
        //   This fires before the HTTP/WS split (at the TLS layer), covering both connection types.
        let wsChannelConfig = HTTP1WebSocketUpgradeChannel.Configuration(
            http1: HTTP1Channel.Configuration(additionalChannelHandlers: []),
            ws: WebSocketServerConfiguration(
                maxFrameSize: 16 * 1024 * 1024,
                autoPing: .disabled
            )
        )
        let wsResponder = router.buildResponder()
        let capturedTlsConfig = tlsConfig
        let serverBuilder = HTTPServerBuilder { responder in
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

        router.get("/healthz") { _, _ -> String in "ok" }
        router.get("/readyz") { _, _ -> String in "ok" }

        // Capture actor-isolated properties into local lets so @Sendable closures can reference them.
        let podLogIndex = self.podLogIndex
        let logsBaseDir = self.logsBaseDir
        let logger = self.logger
        let tokenReviewer = self.tokenReviewer
        let accessReviewer = self.accessReviewer
        let capturedNodeName = self.nodeName
        let execRunner = self.execRunner
        let metricsProvider = self.metricsProvider
        let portForwardIdx = self.portForwardIndex
        let portForwardRnr = self.portForwardRunner

        // M4: /containerLogs — delegate to file-level helper to keep buildRouter complexity low.
        router.get("/containerLogs/{namespace}/{pod}/{container}") { request, context in
            await handleContainerLogsRequest(
                request: request, context: context,
                podLogIndex: podLogIndex, logsBaseDir: logsBaseDir,
                logger: logger, tokenReviewer: tokenReviewer,
                accessReviewer: accessReviewer, nodeName: capturedNodeName
            )
        }

        // M5: /exec and /attach WebSocket — v5.channel.k8s.io
        // M11-A: Authorization is performed inside the upgrade handlers.
        // Do not throw in shouldUpgrade (swallowed as 400 in F1 live testing).
        let shouldUpgradeExec: @Sendable (Request, KubeletRequestContext) -> RouterShouldUpgrade = { request, context in
            let protocols =
                request.headers[.secWebSocketProtocol]?
                .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
            if protocols.contains("v5.channel.k8s.io") {
                return .upgrade(HTTPFields([HTTPField(name: .secWebSocketProtocol, value: "v5.channel.k8s.io")]))
            }
            context.logger.warning(
                "exec/attach: unsupported subprotocol",
                metadata: ["protocols": .string(protocols.joined(separator: ","))]
            )
            return .dontUpgrade
        }

        let onUpgradeExec: @Sendable (WebSocketInboundStream, WebSocketOutboundWriter, WebSocketRouterContext<KubeletRequestContext>) async -> Void =
            { inbound, outbound, context in
                await handleExecUpgrade(
                    inbound: inbound, outbound: outbound, context: context,
                    podLogIndex: podLogIndex, execRunner: execRunner,
                    tokenReviewer: tokenReviewer, accessReviewer: accessReviewer,
                    nodeName: capturedNodeName
                )
            }

        router.ws("/exec/{namespace}/{pod}/{container}", shouldUpgrade: shouldUpgradeExec, onUpgrade: onUpgradeExec)

        // M5: /attach — stdout/stderr via CRI log tail; stdin not supported (ADR-M5-attach).
        let onUpgradeAttach:
            @Sendable (WebSocketInboundStream, WebSocketOutboundWriter, WebSocketRouterContext<KubeletRequestContext>) async -> Void =
                { inbound, outbound, context in
                    await handleAttachUpgrade(
                        inbound: inbound, outbound: outbound, context: context,
                        podLogIndex: podLogIndex, logsBaseDir: logsBaseDir,
                        tokenReviewer: tokenReviewer, accessReviewer: accessReviewer,
                        nodeName: capturedNodeName
                    )
                }

        router.ws("/attach/{namespace}/{pod}/{container}", shouldUpgrade: shouldUpgradeExec, onUpgrade: onUpgradeAttach)

        // F3: /metrics/resource — Prometheus text format for metrics-server.
        router.get("/metrics/resource") { request, context in
            await handleMetricsRequest(
                request: request, context: context,
                metricsProvider: metricsProvider,
                tokenReviewer: tokenReviewer, accessReviewer: accessReviewer,
                nodeName: capturedNodeName
            )
        }

        // M5: /portForward — SPDY/3.1+portforward.k8s.io over WebSocket.
        // Routing: portForwardRunner (exec-relay) > portForwardIndex (direct TCP) > 503.
        // Pre-compute the exec-relay pair so handlePortForwardUpgrade takes 8 params (≤ function_parameter_count limit).
        let execRelayPair: ((any PortForwardRunner), (any ExecRunner))? = portForwardRnr.flatMap { rnr in
            execRunner.map { (rnr, $0) }
        }
        let shouldUpgradePF: @Sendable (Request, KubeletRequestContext) -> RouterShouldUpgrade = { request, _ in
            let protocols =
                request.headers[.secWebSocketProtocol]?
                .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
            if protocols.contains("SPDY/3.1+portforward.k8s.io") {
                return .upgrade(HTTPFields([HTTPField(name: .secWebSocketProtocol, value: "SPDY/3.1+portforward.k8s.io")]))
            }
            return .dontUpgrade
        }

        let onUpgradePF: @Sendable (WebSocketInboundStream, WebSocketOutboundWriter, WebSocketRouterContext<KubeletRequestContext>) async -> Void =
            { inbound, outbound, context in
                await handlePortForwardUpgrade(
                    inbound: inbound, outbound: outbound, context: context,
                    portForwardIdx: portForwardIdx, execRelay: execRelayPair,
                    tokenReviewer: tokenReviewer, accessReviewer: accessReviewer,
                    nodeName: capturedNodeName
                )
            }

        router.ws("/portForward/{namespace}/{pod}", shouldUpgrade: shouldUpgradePF, onUpgrade: onUpgradePF)
        router.ws("/portForward/{namespace}/{pod}/{port}", shouldUpgrade: shouldUpgradePF, onUpgrade: onUpgradePF)

        return router
    }
}

// MARK: - Route handler helpers
//
// These free functions contain the business logic extracted from buildRouter() to keep its
// cyclomatic complexity well below the 15-branch limit. Each function maps to one route.

/// Handles GET /containerLogs/{namespace}/{pod}/{container}.
private func handleContainerLogsRequest(
    request: Request,
    context: KubeletRequestContext,
    podLogIndex: (any PodLogIndex)?,
    logsBaseDir: String?,
    logger: Logger,
    tokenReviewer: (any TokenReviewer)?,
    accessReviewer: (any AccessReviewer)?,
    nodeName: String
) async -> Response {
    // F5: Bearer token authentication + SAR authorization (nodes/proxy get)
    // ClusterRole system:kubelet-api-admin for CN=kube-apiserver-kubelet-client allows
    // nodes/proxy but not pods/log. Corrects the pods/log design from M11 (M12).
    let ns = context.parameters.get("namespace") ?? ""
    let podName = context.parameters.get("pod") ?? ""
    let logsAttrs = ResourceAttributesQuery(
        verb: "get", resource: "nodes", subresource: "proxy", name: nodeName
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
    case .allow: break
    case .unauthorized:
        return Response(
            status: .unauthorized,
            headers: [.wwwAuthenticate: "Bearer realm=\"kubelet\""],
            body: .init(byteBuffer: .init(string: "Unauthorized\n"))
        )
    case .forbidden:
        return Response(status: .forbidden, body: .init(byteBuffer: .init(string: "Forbidden\n")))
    }

    let containerName = context.parameters.get("container") ?? ""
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

    if query.previous {
        return handlePreviousLogs(logFilePath: logFilePath, query: query, containerName: containerName, logger: logger)
    }

    guard FileManager.default.fileExists(atPath: logFilePath) else {
        return Response(status: .notFound, body: .init(byteBuffer: .init(string: "log file not found: \(containerName)\n")))
    }

    let reader = LogReader(logFilePath: logFilePath, logger: logger)
    if !query.follow {
        let lines: [String]
        do {
            lines = try reader.readAll(query: query)
        } catch {
            logger.warning("containerLogs: read failed", metadata: ["error": .string("\(error)")])
            return Response(status: .internalServerError, body: .init(byteBuffer: .init(string: "read error\n")))
        }
        return Response(
            status: .ok,
            headers: [.contentType: "text/plain; charset=utf-8"],
            body: .init(byteBuffer: .init(string: lines.joined()))
        )
    }

    let logStream = reader.stream(query: query)
    let responseBody = ResponseBody { writer in
        for await line in logStream {
            try await writer.write(ByteBuffer(string: line))
        }
    }
    return Response(
        status: .ok,
        headers: [.contentType: "text/plain; charset=utf-8", .transferEncoding: "chunked"],
        body: responseBody
    )
}

/// Handles the `previous=true` sub-case of containerLogs.
private func handlePreviousLogs(
    logFilePath: String,
    query: ContainerLogsQuery,
    containerName: String,
    logger: Logger
) -> Response {
    let prevPath = "\(logFilePath).1"
    guard FileManager.default.fileExists(atPath: prevPath) else {
        return Response(status: .notFound, body: .init(byteBuffer: .init(string: "previous log not found\n")))
    }
    let prevQuery = ContainerLogsQuery(
        tailLines: query.tailLines, sinceSeconds: query.sinceSeconds, sinceTime: query.sinceTime,
        timestamps: query.timestamps, previous: false, limitBytes: query.limitBytes, follow: false
    )
    let reader = LogReader(logFilePath: prevPath, logger: logger)
    let lines: [String]
    do {
        lines = try reader.readAll(query: prevQuery)
    } catch {
        logger.warning("containerLogs: read previous failed", metadata: ["error": .string("\(error)")])
        return Response(status: .internalServerError, body: .init(byteBuffer: .init(string: "read error\n")))
    }
    return Response(
        status: .ok,
        headers: [.contentType: "text/plain; charset=utf-8"],
        body: .init(byteBuffer: .init(string: lines.joined()))
    )
}

/// Handles WebSocket upgrade for /exec — runs exec bridge after auth.
private func handleExecUpgrade(
    inbound: WebSocketInboundStream,
    outbound: WebSocketOutboundWriter,
    context: WebSocketRouterContext<KubeletRequestContext>,
    podLogIndex: (any PodLogIndex)?,
    execRunner: (any ExecRunner)?,
    tokenReviewer: (any TokenReviewer)?,
    accessReviewer: (any AccessReviewer)?,
    nodeName: String
) async {
    // Path pattern: /{verb}/{namespace}/{pod}/{container}
    let components = context.request.uri.path.split(separator: "/", omittingEmptySubsequences: true)
    let ns = components.count > 1 ? String(components[1]) : ""
    let podName = components.count > 2 ? String(components[2]) : ""
    let containerName = components.count > 3 ? String(components[3]) : ""

    context.logger.info(
        "exec/attach WebSocket",
        metadata: ["ns": .string(ns), "pod": .string(podName), "container": .string(containerName)]
    )

    // M11-A: authorization. When reviewer==nil, .allow is returned (auth-mode none regression guard).
    // M11 mTLS: if a peer cert is presented, pass CN/O to the SAR.
    let execAttrs = websocketAttrs(nodeName: nodeName)
    let execDecision = await authorize(
        headers: context.request.headers,
        policy: .authorized(execAttrs),
        reviewer: tokenReviewer,
        accessReviewer: accessReviewer,
        peerCertificate: context.requestContext.peerCertificate,
        logger: context.logger
    )
    switch execDecision {
    case .unauthorized:
        if let frame = try? WebSocketCodec.statusFrame(.unauthorized) {
            try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
        }
        return
    case .forbidden:
        if let frame = try? WebSocketCodec.statusFrame(.forbidden) {
            try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
        }
        return
    case .allow:
        break
    }

    guard let index = podLogIndex else {
        let errFrame = try? WebSocketCodec.statusFrame(.nonZeroExit(1))
        if let frame = errFrame { try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame)))) }
        return
    }
    guard let uid = await index.podUID(namespace: ns, name: podName) else {
        context.logger.warning("exec: pod not found", metadata: ["ns": .string(ns), "pod": .string(podName)])
        let errFrame = try? WebSocketCodec.statusFrame(.nonZeroExit(1))
        if let frame = errFrame { try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame)))) }
        return
    }
    guard let runner = execRunner else {
        let errFrame = try? WebSocketCodec.statusFrame(.nonZeroExit(1))
        if let frame = errFrame { try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame)))) }
        return
    }

    let params = parseExecQuery(context.request, containerName: containerName)
    do {
        try await runExecBridge(uid: uid, params: params, runner: runner, inbound: inbound, outbound: outbound, logger: context.logger)
    } catch {
        context.logger.error("exec bridge error", metadata: ["error": .string("\(error)")])
    }
}

/// Handles WebSocket upgrade for /attach — streams CRI logs after auth.
private func handleAttachUpgrade(
    inbound: WebSocketInboundStream,
    outbound: WebSocketOutboundWriter,
    context: WebSocketRouterContext<KubeletRequestContext>,
    podLogIndex: (any PodLogIndex)?,
    logsBaseDir: String?,
    tokenReviewer: (any TokenReviewer)?,
    accessReviewer: (any AccessReviewer)?,
    nodeName: String
) async {
    let components = context.request.uri.path.split(separator: "/", omittingEmptySubsequences: true)
    let ns = components.count > 1 ? String(components[1]) : ""
    let podName = components.count > 2 ? String(components[2]) : ""
    let containerName = components.count > 3 ? String(components[3]) : ""

    context.logger.info(
        "attach WebSocket",
        metadata: ["ns": .string(ns), "pod": .string(podName), "container": .string(containerName)]
    )

    // M11-A: authorization. M11 mTLS: pass peer cert CN/O to SAR if present.
    let attachAttrs = websocketAttrs(nodeName: nodeName)
    let attachDecision = await authorize(
        headers: context.request.headers,
        policy: .authorized(attachAttrs),
        reviewer: tokenReviewer,
        accessReviewer: accessReviewer,
        peerCertificate: context.requestContext.peerCertificate,
        logger: context.logger
    )
    switch attachDecision {
    case .unauthorized:
        if let frame = try? WebSocketCodec.statusFrame(.unauthorized) {
            try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
        }
        return
    case .forbidden:
        if let frame = try? WebSocketCodec.statusFrame(.forbidden) {
            try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
        }
        return
    case .allow:
        break
    }

    guard let index = podLogIndex else {
        let frame = try? WebSocketCodec.statusFrame(.nonZeroExit(1))
        if let frame { try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame)))) }
        return
    }
    guard let uid = await index.podUID(namespace: ns, name: podName) else {
        context.logger.warning("attach: pod not found", metadata: ["ns": .string(ns), "pod": .string(podName)])
        let frame = try? WebSocketCodec.statusFrame(.nonZeroExit(1))
        if let frame { try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame)))) }
        return
    }
    guard let baseDir = logsBaseDir else {
        context.logger.warning("attach: logsBaseDir not configured")
        let frame = try? WebSocketCodec.statusFrame(.nonZeroExit(1))
        if let frame { try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame)))) }
        return
    }

    let qp = context.request.uri.queryParameters
    let wantStdout = qp.get("stdout") != "false" && qp.get("stdout") != "0"
    let wantStderr = qp.get("stderr") != "false" && qp.get("stderr") != "0"

    await runAttachBridge(
        uid: uid, containerName: containerName, logsBaseDir: baseDir,
        stdout: wantStdout, stderr: wantStderr,
        inbound: inbound, outbound: outbound, logger: context.logger
    )
}

/// Handles GET /metrics/resource — Prometheus text format for metrics-server.
private func handleMetricsRequest(
    request: Request,
    context: KubeletRequestContext,
    metricsProvider: (any MetricsProvider)?,
    tokenReviewer: (any TokenReviewer)?,
    accessReviewer: (any AccessReviewer)?,
    nodeName: String
) async -> Response {
    // F5: Bearer token authentication + SAR (nodes/metrics get name=<nodeName>).
    let metricsAttrs = ResourceAttributesQuery(
        verb: "get", resource: "nodes", subresource: "metrics", name: nodeName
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
    case .allow: break
    case .unauthorized:
        return Response(
            status: .unauthorized,
            headers: [.wwwAuthenticate: "Bearer realm=\"kubelet\""],
            body: .init(byteBuffer: .init(string: "Unauthorized\n"))
        )
    case .forbidden:
        return Response(status: .forbidden, body: .init(byteBuffer: .init(string: "Forbidden\n")))
    }

    guard let provider = metricsProvider else {
        return Response(status: .serviceUnavailable, body: .init(byteBuffer: .init(string: "metrics provider not available\n")))
    }
    let snapshot = await provider.collectMetrics(forNode: nodeName)
    let body = ResourceMetrics.render(snapshot: snapshot)
    return Response(
        status: .ok,
        headers: [.contentType: "text/plain; version=0.0.4"],
        body: .init(byteBuffer: .init(string: body))
    )
}

/// Handles WebSocket upgrade for /portForward — SPDY/3.1+portforward.k8s.io.
/// `execRelay` bundles portForwardRunner + execRunner to stay within the 8-parameter limit.
private func handlePortForwardUpgrade(
    inbound: WebSocketInboundStream,
    outbound: WebSocketOutboundWriter,
    context: WebSocketRouterContext<KubeletRequestContext>,
    portForwardIdx: (any PortForwardIndex)?,
    execRelay: ((any PortForwardRunner), (any ExecRunner))?,
    tokenReviewer: (any TokenReviewer)?,
    accessReviewer: (any AccessReviewer)?,
    nodeName: String
) async {
    let comps = context.request.uri.path.split(separator: "/", omittingEmptySubsequences: true)
    let ns = comps.count > 1 ? String(comps[1]) : ""
    let podName = comps.count > 2 ? String(comps[2]) : ""

    context.logger.info("portforward WebSocket", metadata: ["ns": .string(ns), "pod": .string(podName)])

    // M11-A: authorization. portforward uses WebSocket close (not ch3) to signal errors.
    let pfAttrs = websocketAttrs(nodeName: nodeName)
    let pfDecision = await authorize(
        headers: context.request.headers,
        policy: .authorized(pfAttrs),
        reviewer: tokenReviewer,
        accessReviewer: accessReviewer,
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

    // Prefer exec-relay path (vmnet pod IPs not directly reachable from host).
    if let (runner, execRnr) = execRelay {
        guard let target = await runner.podExecTarget(namespace: ns, name: podName) else {
            context.logger.warning("portforward: pod not found", metadata: ["ns": .string(ns), "pod": .string(podName)])
            return
        }
        await runPortForwardBridgeViaExec(
            podUID: target.uid, containerName: target.containerName,
            execRunner: execRnr, inbound: inbound, outbound: outbound, logger: context.logger
        )
        return
    }

    // Fallback: direct TCP dial (requires host→podIP routing).
    guard let pfIndex = portForwardIdx else {
        context.logger.warning("portforward: no PortForwardRunner or PortForwardIndex configured")
        return
    }
    guard let podIP = await pfIndex.podIP(namespace: ns, name: podName) else {
        context.logger.warning("portforward: pod not found", metadata: ["ns": .string(ns), "pod": .string(podName)])
        return
    }
    await runPortForwardBridge(podIP: podIP, inbound: inbound, outbound: outbound, logger: context.logger)
}

// MARK: - Query parsing

/// Builds a `ContainerLogsQuery` from an HTTP request.
private func parseLogsQuery(_ request: Request) -> ContainerLogsQuery {
    let qp = request.uri.queryParameters

    let tailLines: Int? = qp.get("tailLines").flatMap { Int($0) }
    let sinceSeconds: Double? = qp.get("sinceSeconds").flatMap { Double($0) }
    let sinceTime: Date? = qp.get("sinceTime").flatMap { string in
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: string) ?? ISO8601DateFormatter().date(from: string)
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

// MARK: - WebSocket authorization helper (M11-A, M12 fix)

/// Builds the `ResourceAttributesQuery` used during WebSocket upgrade for exec/attach/portforward.
///
/// Same authorization model as a real kubelet:
///   kubectl exec/attach/pf → apiserver → nodes/proxy get (kubelet endpoint)
/// ClusterRole system:kubelet-api-admin for CN=kube-apiserver-kubelet-client allows
/// nodes/proxy but not pods/exec, pods/attach, etc.
/// Corrects the pods/<sub> create design from M11 to nodes/proxy get (M12).
///
/// Extracted as a pure function for testability.
func websocketAttrs(nodeName: String) -> ResourceAttributesQuery {
    ResourceAttributesQuery(
        verb: "get",
        resource: "nodes",
        subresource: "proxy",
        name: nodeName
    )
}

// MARK: - Exec query parsing

/// Builds `ExecParams` from an HTTP/WebSocket request.
/// kubectl exec passes command as repeated keys in the query string.
/// Uses formDecode, the same as S3.
func formDecode(_ string: Substring) -> String {
    let plusReplaced = string.replacingOccurrences(of: "+", with: "%20")
    return plusReplaced.removingPercentEncoding ?? String(string)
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
        case "tty": tty = value == "true" || value == "1"
        case "stdin": stdin = value != "false" && value != "0"
        case "stdout": stdout = value != "false" && value != "0"
        case "stderr": stderr = value != "false" && value != "0"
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

/// Bridge between the v5.channel.k8s.io WebSocket and the shim Exec stream.
///
/// Uplink (WebSocket → shim):
///   ch0 (stdin)             → ExecClientEvent.stdin
///   ch4 (resize)            → ExecClientEvent.resize
///   ch255 (StreamClose stdin) → ExecClientEvent.stdinClose
///
/// Downlink (shim → WebSocket):
///   ExecServerEvent.stdout   → ch1
///   ExecServerEvent.stderr   → ch2
///   ExecServerEvent.exitCode → ch3 (metav1.Status)
///
/// On client disconnect, kill the process via ExecSession.cancel().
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

    // Uplink: WebSocket → shim (concurrent receive in a separate Task)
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
                        await session.send(.resize(rows: UInt32(event.height), cols: UInt32(event.width)))
                    }
                case .streamClose:
                    if payload.first == K8sChannel.stdin.rawValue {
                        await session.send(.stdinClose)
                    }
                default: break
                }
            }
        } catch {
            // client disconnected
        }
        await session.cancel()
    }

    defer { inboundTask.cancel() }

    // Downlink: shim → WebSocket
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

/// Generates and returns a self-signed certificate using the openssl command.
///
/// - Parameters:
///   - ip: Primary IP address to include in the certificate SAN.
///   - additionalDNSNames: Additional DNS SAN entries (e.g., all node names for multi-node setups).
///   - validDays: Number of days the certificate is valid.
func generateSelfSignedCert(
    ip: String,
    additionalDNSNames: [String] = [],
    validDays: Int = 3650
) throws -> (cert: NIOSSLCertificate, key: NIOSSLPrivateKey) {
    // Generate unique temporary file names using UUID.
    // swift-testing runs tests concurrently, so fixed names could cause multiple tests to
    // write to the same file, resulting in cert/key mismatches (source of flakiness).
    let tmpDir = FileManager.default.temporaryDirectory
    let unique = UUID().uuidString
    let keyPath = tmpDir.appendingPathComponent("kanata-kubelet-key-\(unique).pem").path
    let certPath = tmpDir.appendingPathComponent("kanata-kubelet-cert-\(unique).pem").path

    // Delete temporary files after reading cert/key.
    defer {
        try? FileManager.default.removeItem(atPath: keyPath)
        try? FileManager.default.removeItem(atPath: certPath)
    }

    // Build SAN entries. Prepend "DNS:" to each additional DNS name before joining.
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
