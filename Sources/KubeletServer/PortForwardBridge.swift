import Foundation
import HummingbirdWebSocket
import KanataCore
import Logging
import NIOCore
import NIOFoundationCompat
import NIOPosix

// MARK: - portforward WebSocket bridge
//
// kubelet /portForward/{ns}/{pod} endpoint.
// Subprotocol: SPDY/3.1+portforward.k8s.io
//
// One WebSocket binary message = one SPDY frame.
// Each SPDY stream carries a port number and a streamType (data/error).
//
// Two implementations:
//   runPortForwardBridge          — direct TCP dial to podIP:port (legacy; host→podIP must be routable)
//   runPortForwardBridgeViaExec   — exec-relay via kanata-probe portforward (no direct IP reachability needed)
//
// The error stream is dedicated to error messages (normally empty).

/// State for a single port-forward request ID
private final class PortForwardStream: @unchecked Sendable {
    let streamID: UInt32
    let port: UInt16
    let streamType: String  // "data" or "error"
    var peerDataStreamID: UInt32?
    var tcpChannel: Channel?  // data streams only (TCP path)
    var execSession: (any ExecSession)?  // data streams only (exec-relay path)

    init(streamID: UInt32, port: UInt16, streamType: String) {
        self.streamID = streamID
        self.port = port
        self.streamType = streamType
    }
}

/// Full state of a portforward session
private actor PortForwardSession {
    /// streamID → stream info
    var streams: [UInt32: PortForwardStream] = [:]
    /// Lookup streams by port and requestID
    var requestIDToStreams: [String: [PortForwardStream]] = [:]
}

// MARK: - Main bridge function (TCP path — legacy)

/// Handles a SPDY/3.1+portforward.k8s.io WebSocket session.
///
/// Each WebSocket message = one SPDY frame.
/// Bridges data streams via TCP dial to podIP:port.
func runPortForwardBridge(
    podIP: String,
    inbound: WebSocketInboundStream,
    outbound: WebSocketOutboundWriter,
    logger: Logger
) async {
    logger.info("portforward bridge started", metadata: ["podIP": .string(podIP)])

    let parser = SPDYFrameParser(logger: logger)
    let compressor = SPDYHeaderCompressor()
    let session = PortForwardSession()
    // NIO event loop group (for TCP dial)
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    defer {
        // Cannot use syncShutdownGracefully in an async context.
        // Shut down in the background.
        let capturedGroup = group
        Task.detached { try? await capturedGroup.shutdownGracefully() }
    }

    // SYN_REPLY send helper
    func sendSynReply(streamID: UInt32, headers: [String: String]) async {
        do {
            let compressed = try compressor.compress(headers)
            if compressed.isEmpty {
                // The persistent SPDY zlib context returned 0 bytes with Z_BUF_ERROR.
                // This normally does not occur with Z_SYNC_FLUSH and non-empty input.
                logger.warning(
                    "portforward: SYN_REPLY compressed headers is empty",
                    metadata: ["streamID": .stringConvertible(streamID)])
            }
            logger.info(
                "portforward: sending SYN_REPLY",
                metadata: [
                    "streamID": .stringConvertible(streamID),
                    "compressedHeaderBytes": .stringConvertible(compressed.count),
                ])
            let frame = SPDYFrameSerializer.synReply(streamID: streamID, compressedHeaders: compressed)
            do {
                try await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
                logger.info(
                    "portforward: SYN_REPLY sent ok",
                    metadata: [
                        "streamID": .stringConvertible(streamID),
                        "totalFrameBytes": .stringConvertible(frame.count),
                    ])
            } catch {
                logger.warning(
                    "portforward: SYN_REPLY write error",
                    metadata: [
                        "streamID": .stringConvertible(streamID),
                        "error": .string("\(error)"),
                    ])
            }
        } catch {
            logger.warning(
                "portforward: SYN_REPLY encode error",
                metadata: [
                    "streamID": .stringConvertible(streamID),
                    "error": .string("\(error)"),
                ])
        }
    }

    // RST_STREAM send helper
    func sendRstStream(streamID: UInt32, status: UInt32) async {
        let frame = SPDYFrameSerializer.rstStream(streamID: streamID, status: status)
        try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
    }

    // Per-frame dispatch extracted as a nested function to keep outer loop complexity low.
    func handleSPDYFrame(_ spFrame: SPDYFrame) async {
        switch spFrame {
        case .synStream(let streamID, let flags, let headers):
            let streamType = headers[portforwardStreamTypeHeader] ?? ""
            let portStr = headers[portforwardPortHeader] ?? "0"
            let requestID = headers[portforwardRequestIDHeader] ?? ""
            guard let port = UInt16(portStr), port > 0 else {
                await sendRstStream(streamID: streamID, status: 1)
                return
            }

            logger.info(
                "portforward: SYN_STREAM received",
                metadata: [
                    "streamID": .stringConvertible(streamID),
                    "type": .string(streamType),
                    "port": .stringConvertible(port),
                    "requestID": .string(requestID),
                ])

            let stream = PortForwardStream(streamID: streamID, port: port, streamType: streamType)
            await session.addStream(stream, requestID: requestID)
            await sendSynReply(streamID: streamID, headers: [:])

            if streamType == portforwardStreamTypeData {
                let target = "\(podIP):\(port)"
                logger.info("portforward: connecting TCP", metadata: ["target": .string(target)])
                do {
                    let channel = try await connectTCP(
                        host: podIP,
                        port: Int(port),
                        group: group,
                        streamID: streamID,
                        outbound: outbound,
                        logger: logger
                    )
                    await session.setChannel(streamID: streamID, channel: channel)
                } catch {
                    logger.warning(
                        "portforward: TCP connect failed",
                        metadata: ["target": .string(target), "error": .string("\(error)")])
                    let errData = Data("\(error)".utf8)
                    if let errStreamID = await session.errorStreamID(requestID: requestID) {
                        let errFrame = SPDYFrameSerializer.dataFrame(streamID: errStreamID, flags: 0, payload: errData)
                        try? await outbound.write(.binary(ByteBuffer(bytes: Array(errFrame))))
                        let finFrame = SPDYFrameSerializer.dataFrame(streamID: errStreamID, flags: 0x01, payload: Data())
                        try? await outbound.write(.binary(ByteBuffer(bytes: Array(finFrame))))
                    }
                    await sendRstStream(streamID: streamID, status: 1)
                }
            }
            _ = flags  // FIN on SYN_STREAM is rare; ignore it

        case .data(let streamID, let flags, let payload):
            if !payload.isEmpty {
                if let channel = await session.channel(streamID: streamID) {
                    var buf = channel.allocator.buffer(capacity: payload.count)
                    buf.writeBytes(payload)
                    try? await channel.writeAndFlush(buf)
                }
            }
            if flags & 0x01 != 0 {
                if let channel = await session.channel(streamID: streamID) {
                    try? await channel.close()
                    await session.removeStream(streamID: streamID)
                }
            }

        case .rstStream(let streamID, _):
            if let channel = await session.channel(streamID: streamID) {
                try? await channel.close()
            }
            await session.removeStream(streamID: streamID)

        case .ping(let id):
            var pingReply = Data(count: 12)
            pingReply[0] = 0x80; pingReply[1] = 0x03; pingReply[2] = 0x00; pingReply[3] = 0x06
            pingReply[4] = 0x00; pingReply[5] = 0x00; pingReply[6] = 0x00; pingReply[7] = 0x04
            pingReply[8] = UInt8((id >> 24) & 0xFF)
            pingReply[9] = UInt8((id >> 16) & 0xFF)
            pingReply[10] = UInt8((id >> 8) & 0xFF)
            pingReply[11] = UInt8(id & 0xFF)
            try? await outbound.write(.binary(ByteBuffer(bytes: Array(pingReply))))

        case .settings, .goAway, .synReply, .windowUpdate, .unknown:
            break
        }
    }

    do {
        for try await msg in inbound {
            logger.debug(
                "portforward: inbound msg",
                metadata: [
                    "opcode": .string("\(msg.opcode)"),
                    "bytes": .stringConvertible(msg.data.readableBytes),
                ])
            guard msg.opcode == .binary else { continue }
            let raw = Data(buffer: msg.data)
            let frames = parser.feedAndParse(raw)
            for spFrame in frames {
                await handleSPDYFrame(spFrame)
            }
        }
    } catch {
        logger.warning("portforward: inbound error", metadata: ["error": .string("\(error)")])
    }

    // Session ended → close all TCP connections
    for channel in await session.allChannels() {
        try? await channel.close()
    }
    logger.info("portforward bridge done", metadata: ["podIP": .string(podIP)])
}

// MARK: - Exec-relay bridge function

/// Handles a SPDY/3.1+portforward.k8s.io WebSocket session via exec relay.
///
/// Each WebSocket message = one SPDY frame.
/// Instead of dialing podIP:port directly (which fails with EHOSTUNREACH because vmnet pod IPs
/// are not routable from the macOS host), each data stream starts a
/// `kanata-probe portforward --host 127.0.0.1 --port <port>` exec session inside the pod VM.
/// The probe connects to the container port via the VM-internal loopback, requiring no direct
/// IP reachability from the host.
///
/// Teardown discipline (fd leak prevention — lesson from APIServerProxy exec tunnel fd leak):
///   Every exec session acquired in response to a SYN_STREAM must be cancelled on:
///     - SPDY RST_STREAM for that stream
///     - SPDY DATA with FIN flag (0x01) for that stream
///     - WebSocket inbound loop exit (session end) — all remaining sessions cancelled
///   session.cancel() is always called via Task.detached to guarantee completion even if
///   the current Task is already cancelled (same pattern as HostPortProxy.teardownSession).
func runPortForwardBridgeViaExec(
    podUID: String,
    containerName: String,
    execRunner: any ExecRunner,
    inbound: WebSocketInboundStream,
    outbound: WebSocketOutboundWriter,
    logger: Logger
) async {
    logger.info(
        "portforward exec-relay bridge started",
        metadata: ["podUID": .string(podUID), "container": .string(containerName)]
    )

    let parser = SPDYFrameParser(logger: logger)
    let compressor = SPDYHeaderCompressor()
    let pfSession = PortForwardSession()

    // SYN_REPLY send helper
    func sendSynReply(streamID: UInt32, headers: [String: String]) async {
        do {
            let compressed = try compressor.compress(headers)
            if compressed.isEmpty {
                logger.warning(
                    "portforward: SYN_REPLY compressed headers is empty",
                    metadata: ["streamID": .stringConvertible(streamID)])
            }
            logger.info(
                "portforward: sending SYN_REPLY",
                metadata: [
                    "streamID": .stringConvertible(streamID),
                    "compressedHeaderBytes": .stringConvertible(compressed.count),
                ])
            let frame = SPDYFrameSerializer.synReply(streamID: streamID, compressedHeaders: compressed)
            do {
                try await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
                logger.info(
                    "portforward: SYN_REPLY sent ok",
                    metadata: [
                        "streamID": .stringConvertible(streamID),
                        "totalFrameBytes": .stringConvertible(frame.count),
                    ])
            } catch {
                logger.warning(
                    "portforward: SYN_REPLY write error",
                    metadata: [
                        "streamID": .stringConvertible(streamID),
                        "error": .string("\(error)"),
                    ])
            }
        } catch {
            logger.warning(
                "portforward: SYN_REPLY encode error",
                metadata: [
                    "streamID": .stringConvertible(streamID),
                    "error": .string("\(error)"),
                ])
        }
    }

    // RST_STREAM send helper
    func sendRstStream(streamID: UInt32, status: UInt32) async {
        let frame = SPDYFrameSerializer.rstStream(streamID: streamID, status: status)
        try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
    }

    // Cancel a single exec session safely.
    // Run on Task.detached so it completes even if the current Task is cancelled
    // (mirrors HostPortProxy.teardownSession).
    func cancelExecSession(_ execSession: any ExecSession) async {
        await Task.detached { await execSession.cancel() }.value
    }

    // .synStream case extracted to its own nested function (keeps handleSPDYFrameViaExec complexity low).
    func handleSynStreamViaExec(streamID: UInt32, flags: UInt8, headers: [String: String]) async {
        let streamType = headers[portforwardStreamTypeHeader] ?? ""
        let portStr = headers[portforwardPortHeader] ?? "0"
        let requestID = headers[portforwardRequestIDHeader] ?? ""
        guard let port = UInt16(portStr), port > 0 else {
            await sendRstStream(streamID: streamID, status: 1)
            return
        }

        logger.info(
            "portforward: SYN_STREAM received",
            metadata: [
                "streamID": .stringConvertible(streamID), "type": .string(streamType),
                "port": .stringConvertible(port), "requestID": .string(requestID),
            ])

        let stream = PortForwardStream(streamID: streamID, port: port, streamType: streamType)
        await pfSession.addStream(stream, requestID: requestID)
        await sendSynReply(streamID: streamID, headers: [:])

        guard streamType == portforwardStreamTypeData else {
            _ = flags; return
        }

        logger.info(
            "portforward: starting exec relay",
            metadata: ["streamID": .stringConvertible(streamID), "port": .stringConvertible(port)]
        )
        do {
            guard
                let execSess = try await execRunner.startExec(
                    podUID: podUID,
                    params: ExecParams(
                        containerName: containerName,
                        command: ["/run/kanata/bin/kanata-probe", "portforward", "--host", "127.0.0.1", "--port", "\(port)"],
                        tty: false, stdin: true, stdout: true, stderr: false
                    )
                )
            else {
                logger.warning(
                    "portforward: startExec returned nil",
                    metadata: ["streamID": .stringConvertible(streamID), "port": .stringConvertible(port)]
                )
                let errMsg = Data("exec session not available".utf8)
                if let errStreamID = await pfSession.errorStreamID(requestID: requestID) {
                    let errFrame = SPDYFrameSerializer.dataFrame(streamID: errStreamID, flags: 0, payload: errMsg)
                    try? await outbound.write(.binary(ByteBuffer(bytes: Array(errFrame))))
                    let finFrame = SPDYFrameSerializer.dataFrame(streamID: errStreamID, flags: 0x01, payload: Data())
                    try? await outbound.write(.binary(ByteBuffer(bytes: Array(finFrame))))
                }
                await sendRstStream(streamID: streamID, status: 1)
                return
            }

            await pfSession.setExecSession(streamID: streamID, execSession: execSess)
            // Drive exec stdout → SPDY DATA in a background task (extracted to reduce closure complexity).
            let capturedOutbound = outbound
            let capturedLogger = logger
            Task { await driveExecStdoutToSPDY(streamID: streamID, execSess: execSess, outbound: capturedOutbound, logger: capturedLogger) }
        } catch {
            logger.warning(
                "portforward: startExec failed",
                metadata: ["streamID": .stringConvertible(streamID), "port": .stringConvertible(port), "error": .string("\(error)")]
            )
            let errData = Data("\(error)".utf8)
            if let errStreamID = await pfSession.errorStreamID(requestID: requestID) {
                let errFrame = SPDYFrameSerializer.dataFrame(streamID: errStreamID, flags: 0, payload: errData)
                try? await outbound.write(.binary(ByteBuffer(bytes: Array(errFrame))))
                let finFrame = SPDYFrameSerializer.dataFrame(streamID: errStreamID, flags: 0x01, payload: Data())
                try? await outbound.write(.binary(ByteBuffer(bytes: Array(finFrame))))
            }
            await sendRstStream(streamID: streamID, status: 1)
        }
        _ = flags  // FIN on SYN_STREAM is rare; ignore it
    }

    // Per-frame dispatch: .synStream delegated to handleSynStreamViaExec to keep complexity low.
    func handleSPDYFrameViaExec(_ spFrame: SPDYFrame) async {
        switch spFrame {
        case .synStream(let streamID, let flags, let headers):
            await handleSynStreamViaExec(streamID: streamID, flags: flags, headers: headers)

        case .data(let streamID, let flags, let payload):
            if !payload.isEmpty {
                if let execSess = await pfSession.execSession(streamID: streamID) {
                    await execSess.send(.stdin(payload))
                }
            }
            if flags & 0x01 != 0 {
                if let execSess = await pfSession.execSession(streamID: streamID) {
                    await cancelExecSession(execSess)
                    await pfSession.removeStream(streamID: streamID)
                }
            }

        case .rstStream(let streamID, _):
            if let execSess = await pfSession.execSession(streamID: streamID) {
                await cancelExecSession(execSess)
            }
            await pfSession.removeStream(streamID: streamID)

        case .ping(let id):
            var pingReply = Data(count: 12)
            pingReply[0] = 0x80; pingReply[1] = 0x03; pingReply[2] = 0x00; pingReply[3] = 0x06
            pingReply[4] = 0x00; pingReply[5] = 0x00; pingReply[6] = 0x00; pingReply[7] = 0x04
            pingReply[8] = UInt8((id >> 24) & 0xFF)
            pingReply[9] = UInt8((id >> 16) & 0xFF)
            pingReply[10] = UInt8((id >> 8) & 0xFF)
            pingReply[11] = UInt8(id & 0xFF)
            try? await outbound.write(.binary(ByteBuffer(bytes: Array(pingReply))))

        case .settings, .goAway, .synReply, .windowUpdate, .unknown:
            break
        }
    }

    do {
        for try await msg in inbound {
            logger.debug(
                "portforward: inbound msg",
                metadata: [
                    "opcode": .string("\(msg.opcode)"),
                    "bytes": .stringConvertible(msg.data.readableBytes),
                ])
            guard msg.opcode == .binary else { continue }
            let raw = Data(buffer: msg.data)
            let frames = parser.feedAndParse(raw)
            for spFrame in frames {
                await handleSPDYFrameViaExec(spFrame)
            }
        }
    } catch {
        logger.warning("portforward: inbound error", metadata: ["error": .string("\(error)")])
    }

    // Session ended → cancel all remaining exec sessions (fd leak prevention)
    // Task.detached guarantees completion even if the current Task is cancelled.
    for execSess in await pfSession.allExecSessions() {
        await cancelExecSession(execSess)
    }
    logger.info(
        "portforward exec-relay bridge done",
        metadata: ["podUID": .string(podUID), "container": .string(containerName)]
    )
}

// MARK: - PortForwardSession extensions

extension PortForwardSession {
    func addStream(_ stream: PortForwardStream, requestID: String) {
        streams[stream.streamID] = stream
        if !requestID.isEmpty {
            requestIDToStreams[requestID, default: []].append(stream)
        }
    }

    func setChannel(streamID: UInt32, channel: Channel) {
        streams[streamID]?.tcpChannel = channel
    }

    func channel(streamID: UInt32) -> Channel? {
        streams[streamID]?.tcpChannel
    }

    func setExecSession(streamID: UInt32, execSession: any ExecSession) {
        streams[streamID]?.execSession = execSession
    }

    func execSession(streamID: UInt32) -> (any ExecSession)? {
        streams[streamID]?.execSession
    }

    func removeStream(streamID: UInt32) {
        if let stream = streams.removeValue(forKey: streamID) {
            for (key, arr) in requestIDToStreams {
                requestIDToStreams[key] = arr.filter { $0.streamID != stream.streamID }
            }
        }
    }

    func errorStreamID(requestID: String) -> UInt32? {
        requestIDToStreams[requestID]?
            .first(where: { $0.streamType == portforwardStreamTypeError })?.streamID
    }

    func allChannels() -> [Channel] {
        streams.values.compactMap { $0.tcpChannel }
    }

    func allExecSessions() -> [any ExecSession] {
        streams.values.compactMap { $0.execSession }
    }
}

// MARK: - TCP dial

/// Establishes a TCP connection to podIP:port and forwards received data as WebSocket DATA frames.
private func connectTCP(
    host: String,
    port: Int,
    group: EventLoopGroup,
    streamID: UInt32,
    outbound: WebSocketOutboundWriter,
    logger: Logger
) async throws -> Channel {
    let bootstrap = ClientBootstrap(group: group)
        .channelInitializer { channel in
            channel.pipeline.addHandler(
                PortForwardTCPHandler(
                    streamID: streamID,
                    outbound: outbound,
                    logger: logger
                ))
        }

    return try await bootstrap.connect(host: host, port: port).get()
}

// MARK: - NIO channel handler for TCP→WebSocket forwarding

private final class PortForwardTCPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let streamID: UInt32
    private let outbound: WebSocketOutboundWriter
    private let logger: Logger

    init(streamID: UInt32, outbound: WebSocketOutboundWriter, logger: Logger) {
        self.streamID = streamID
        self.outbound = outbound
        self.logger = logger
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buf = unwrapInboundIn(data)
        guard let bytes = buf.readBytes(length: buf.readableBytes) else { return }
        let payload = Data(bytes)
        let frame = SPDYFrameSerializer.dataFrame(streamID: streamID, flags: 0, payload: payload)
        // Write to WebSocket asynchronously via Task
        let outbound = self.outbound
        Task {
            try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        // When TCP closes, send a DATA frame with the FIN flag
        let frame = SPDYFrameSerializer.dataFrame(streamID: streamID, flags: 0x01, payload: Data())
        let outbound = self.outbound
        Task {
            try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        logger.warning(
            "portforward TCP error",
            metadata: ["streamID": .stringConvertible(streamID), "error": .string("\(error)")])
        context.close(promise: nil)
    }
}

// MARK: - Exec stdout driver

/// Drives exec session stdout events to SPDY DATA frames on the given WebSocket outbound writer.
/// Extracted from the Task closure inside handleSynStreamViaExec to keep that function's
/// cyclomatic complexity below the 15-branch limit.
private func driveExecStdoutToSPDY(
    streamID: UInt32,
    execSess: any ExecSession,
    outbound: WebSocketOutboundWriter,
    logger: Logger
) async {
    for await event in execSess.serverEvents {
        switch event {
        case .stdout(let data):
            let dataFrame = SPDYFrameSerializer.dataFrame(streamID: streamID, flags: 0, payload: data)
            try? await outbound.write(.binary(ByteBuffer(bytes: Array(dataFrame))))
        case .stderr:
            break  // stderr disabled in ExecParams; ignore
        case .exitCode:
            let finFrame = SPDYFrameSerializer.dataFrame(streamID: streamID, flags: 0x01, payload: Data())
            try? await outbound.write(.binary(ByteBuffer(bytes: Array(finFrame))))
            logger.debug("portforward: exec relay exited", metadata: ["streamID": .stringConvertible(streamID)])
            return
        }
    }
    // Stream closed without exit code (e.g. session cancelled)
    let finFrame = SPDYFrameSerializer.dataFrame(streamID: streamID, flags: 0x01, payload: Data())
    try? await outbound.write(.binary(ByteBuffer(bytes: Array(finFrame))))
}
