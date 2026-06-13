import Foundation
import Logging
import NIOCore
import NIOFoundationCompat
import NIOPosix
import HummingbirdWebSocket

// MARK: - portforward WebSocket ブリッジ
//
// kubelet /portForward/{ns}/{pod} エンドポイント。
// サブプロトコル: SPDY/3.1+portforward.k8s.io
//
// WebSocket バイナリメッセージ 1 つ = SPDY フレーム 1 つ。
// 各 SPDY ストリームはポート番号と streamType (data/error) を持つ。
// data ストリームはホストから podIP:port に TCP 直接接続してブリッジする。
// error ストリームはエラーメッセージ専用(通常は空)。

/// 1 つの port-forward リクエスト ID に対する状態
private final class PortForwardStream: @unchecked Sendable {
    let streamID: UInt32
    let port: UInt16
    let streamType: String  // "data" or "error"
    var peerDataStreamID: UInt32?
    var tcpChannel: Channel?  // data ストリームのみ

    init(streamID: UInt32, port: UInt16, streamType: String) {
        self.streamID = streamID
        self.port = port
        self.streamType = streamType
    }
}

/// portforward セッション全体の状態
private actor PortForwardSession {
    /// streamID → stream 情報
    var streams: [UInt32: PortForwardStream] = [:]
    /// portとrequestIDから対応するストリームを探す
    var requestIDToStreams: [String: [PortForwardStream]] = [:]
}

// MARK: - Main bridge function

/// SPDY/3.1+portforward.k8s.io WebSocket セッションを処理する。
///
/// 各 WebSocket メッセージ = 1 SPDY フレーム。
/// data ストリームを TCP dial → podIP:port にブリッジする。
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
    // NIO event loop group (TCP dial 用)
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    defer {
        // async context なので syncShutdownGracefully は使えない。
        // バックグラウンドで終了させる。
        let g = group
        Task.detached { try? await g.shutdownGracefully() }
    }

    // SYN_REPLY 送信ヘルパー
    func sendSynReply(streamID: UInt32, headers: [String: String]) async {
        do {
            let compressed = try compressor.compress(headers)
            if compressed.isEmpty {
                // SPDY zlib 永続コンテキストが Z_BUF_ERROR で 0 バイト返した。
                // Z_SYNC_FLUSH + 空でない入力なら通常発生しない。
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

    // RST_STREAM 送信ヘルパー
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

            // feedAndParse: WebSocket メッセージ境界をまたぐフレームをバッファリングして再構成する。
            // 1 メッセージに複数フレーム・分割フレームの両方に対応。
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

                // SYN_REPLY を即時返す
                await sendSynReply(streamID: streamID, headers: [:])

                if streamType == portforwardStreamTypeData {
                    // TCP コネクションを確立してブリッジ開始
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
                        // error ストリームにエラーを送る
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
                // error ストリームは TCP 接続しない

                let _ = flags  // FIN on SYN_STREAM はまれだが無視

            case .data(let streamID, let flags, let payload):
                if !payload.isEmpty {
                    if let channel = await session.channel(streamID: streamID) {
                        var buf = channel.allocator.buffer(capacity: payload.count)
                        buf.writeBytes(payload)
                        try? await channel.writeAndFlush(buf)
                    }
                }
                // FIN フラグ → TCP close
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
                // PING に応答 (サーバーが偶数 ID で返す)
                // PING フレーム: [0x80, 0x03, 0x00, 0x06(type), 0x00, 0x00, 0x00, 0x04(len), id(4)]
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
                break  // 無視
            }
            }  // end for frame in frames
        }
    } catch {
        logger.warning("portforward: inbound error", metadata: ["error": .string("\(error)")])
    }

    // セッション終了 → 全 TCP 接続を閉じる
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

/// podIP:port へ TCP 接続を確立し、受信データを WebSocket DATA フレームとして送る。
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
        // WebSocket への書き込みは Task で非同期に
        let outbound = self.outbound
        Task {
            try? await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        // TCP が閉じたら FIN フラグ付き DATA を送る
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
