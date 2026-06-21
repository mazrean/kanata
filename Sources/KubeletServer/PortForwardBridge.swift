import Foundation
import Logging
import NIOCore
import NIOFoundationCompat
import NIOPosix
import HummingbirdWebSocket

// MARK: - portforward WebSocket bridge
//
// kubelet /portForward/{ns}/{pod} endpoint.
// Subprotocol: SPDY/3.1+portforward.k8s.io
//
// One WebSocket binary message = one SPDY frame.
// Each SPDY stream carries a port number and a streamType (data/error).
// The data stream is bridged via a direct TCP connection from the host to podIP:port.
// The error stream is dedicated to error messages (normally empty).

/// State for a single port-forward request ID
private final class PortForwardStream: @unchecked Sendable {
    let streamID: UInt32
    let port: UInt16
    let streamType: String  // "data" or "error"
    var peerDataStreamID: UInt32?
    var tcpChannel: Channel?  // data streams only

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

// MARK: - Main bridge function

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
        let g = group
        Task.detached { try? await g.shutdownGracefully() }
    }

    // SYN_REPLY send helper
    func sendSynReply(streamID: UInt32, headers: [String: String]) async {
        do {
            let compressed = try compressor.compress(headers)
            if compressed.isEmpty {
                // The persistent SPDY zlib context returned 0 bytes with Z_BUF_ERROR.
                // This normally does not occur with Z_SYNC_FLUSH and non-empty input.
                logger.warning("portforward: SYN_REPLY compressed headers is empty",
                               metadata: ["streamID": .stringConvertible(streamID)])
            }
            logger.info("portforward: sending SYN_REPLY",
                        metadata: ["streamID": .stringConvertible(streamID),
                                   "compressedHeaderBytes": .stringConvertible(compressed.count)])
            let frame = SPDYFrameSerializer.synReply(streamID: streamID, compressedHeaders: compressed)
            do {
                try await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
                logger.info("portforward: SYN_REPLY sent ok",
                            metadata: ["streamID": .stringConvertible(streamID),
                                       "totalFrameBytes": .stringConvertible(frame.count)])
            } catch {
                logger.warning("portforward: SYN_REPLY write error",
                               metadata: ["streamID": .stringConvertible(streamID),
                                          "error": .string("\(error)")])
            }
        } catch {
            logger.warning("portforward: SYN_REPLY encode error",
                           metadata: ["streamID": .stringConvertible(streamID),
                                      "error": .string("\(error)")])
        }
    }

    // RST_STREAM send helper
    func sendRstStream(streamID: UInt32, status: UInt32) async {
        let frame = SPDYFrameSerializer.rstStream(streamID: streamID, status: status)
        try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
    }

    do {
        for try await msg in inbound {
            logger.debug("portforward: inbound msg",
                         metadata: ["opcode": .string("\(msg.opcode)"),
                                    "bytes": .stringConvertible(msg.data.readableBytes)])
            guard msg.opcode == .binary else { continue }
            let raw = Data(buffer: msg.data)

            // feedAndParse: buffers and reassembles frames that span WebSocket message boundaries.
            // Handles both multiple frames per message and frames split across messages.
            let frames = parser.feedAndParse(raw)
            for frame in frames {

            switch frame {

            case .synStream(let streamID, let flags, let headers):
                let streamType = headers[portforwardStreamTypeHeader] ?? ""
                let portStr    = headers[portforwardPortHeader] ?? "0"
                let requestID  = headers[portforwardRequestIDHeader] ?? ""
                guard let port = UInt16(portStr), port > 0 else {
                    await sendRstStream(streamID: streamID, status: 1)
                    continue
                }

                logger.info("portforward: SYN_STREAM received",
                            metadata: ["streamID": .stringConvertible(streamID),
                                       "type": .string(streamType),
                                       "port": .stringConvertible(port),
                                       "requestID": .string(requestID)])

                let stream = PortForwardStream(streamID: streamID, port: port, streamType: streamType)
                await session.addStream(stream, requestID: requestID)

                // Send SYN_REPLY immediately
                await sendSynReply(streamID: streamID, headers: [:])

                if streamType == portforwardStreamTypeData {
                    // Establish TCP connection and start bridging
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
                        logger.warning("portforward: TCP connect failed",
                                       metadata: ["target": .string(target), "error": .string("\(error)")])
                        // Send the error to the error stream
                        let errData = "\(error)".data(using: .utf8) ?? Data()
                        if let errStreamID = await session.errorStreamID(requestID: requestID) {
                            let errFrame = SPDYFrameSerializer.dataFrame(streamID: errStreamID, flags: 0, payload: errData)
                            try? await outbound.write(.binary(ByteBuffer(bytes: Array(errFrame))))
                            let finFrame = SPDYFrameSerializer.dataFrame(streamID: errStreamID, flags: 0x01, payload: Data())
                            try? await outbound.write(.binary(ByteBuffer(bytes: Array(finFrame))))
                        }
                        await sendRstStream(streamID: streamID, status: 1)
                    }
                }
                // error streams do not establish a TCP connection

                let _ = flags  // FIN on SYN_STREAM is rare; ignore it

            case .data(let streamID, let flags, let payload):
                if !payload.isEmpty {
                    if let channel = await session.channel(streamID: streamID) {
                        var buf = channel.allocator.buffer(capacity: payload.count)
                        buf.writeBytes(payload)
                        try? await channel.writeAndFlush(buf)
                    }
                }
                // FIN flag → TCP close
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
                // Respond to PING (server replies with an even ID)
                // PING frame: [0x80, 0x03, 0x00, 0x06(type), 0x00, 0x00, 0x00, 0x04(len), id(4)]
                var pingReply = Data(count: 12)
                pingReply[0] = 0x80
                pingReply[1] = 0x03
                pingReply[2] = 0x00
                pingReply[3] = 0x06
                pingReply[4] = 0x00
                pingReply[5] = 0x00
                pingReply[6] = 0x00
                pingReply[7] = 0x04
                pingReply[8]  = UInt8((id >> 24) & 0xFF)
                pingReply[9]  = UInt8((id >> 16) & 0xFF)
                pingReply[10] = UInt8((id >>  8) & 0xFF)
                pingReply[11] = UInt8( id        & 0xFF)
                try? await outbound.write(.binary(ByteBuffer(bytes: Array(pingReply))))

            case .settings, .goAway, .synReply, .windowUpdate, .unknown:
                break  // ignore
            }
            }  // end for frame in frames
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
            channel.pipeline.addHandler(PortForwardTCPHandler(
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
        logger.warning("portforward TCP error",
                       metadata: ["streamID": .stringConvertible(streamID), "error": .string("\(error)")])
        context.close(promise: nil)
    }
}
