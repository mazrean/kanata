// PodRuntimeImpl+ExecRunner.swift — ExecRunner プロトコルの実装
//
// WebSocket ↔ shim Exec gRPC bidi ストリームのブリッジ。
// KubeletServer が ExecRunner を呼び、このファイルが shim の Exec RPC を駆動する。

import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import KanataCore
import KanataShimAPI
import Logging
import NIOCore

// MARK: - ExecRunner conformance

extension PodRuntimeImpl: ExecRunner {
    public func startExec(podUID: String, params: ExecParams) async throws -> (any ExecSession)? {
        guard let entry = runningShims[podUID] else {
            logger.warning("startExec: shim not found", metadata: ["uid": .string(podUID)])
            return nil
        }
        guard entry.isAlive else {
            logger.warning("startExec: shim not alive", metadata: ["uid": .string(podUID)])
            return nil
        }

        let socketPath = entry.socketPath
        let log = logger

        // M23 CP 収束修正: in-process では exec client も singleton ELG を奪わないよう
        // loopback 専用 ELG に載せる。shim-spawn では従来どおり singleton を使う。
        let execELG: any EventLoopGroup = entry.isInProcess
            ? loopbackEventLoopGroup()
            : .singletonMultiThreadedEventLoopGroup

        // 上り (KubeletServer→shim) を橋渡しする AsyncStream を作る。
        // continuation は ShimExecSession が保持して send() で書き込む。
        let (clientStream, clientContinuation) = AsyncStream<ExecClientEvent>.makeStream()

        // 下り (shim→KubeletServer) を流す AsyncStream。
        let (serverStream, serverContinuation) = AsyncStream<ExecServerEvent>.makeStream()

        let session = ShimExecSession(
            clientContinuation: clientContinuation,
            serverEvents: serverStream,
            logger: log
        )

        // gRPC bidi ストリームを別 Task で駆動する。
        // Task が終了(exit code 受信 or キャンセル)したら serverContinuation を finish する。
        Task {
            defer { serverContinuation.finish() }
            do {
                try await withGRPCClient(
                    transport: .http2NIOPosix(
                        target: .unixDomainSocket(path: socketPath),
                        transportSecurity: .plaintext,
                        eventLoopGroup: execELG
                    )
                ) { grpcClient in
                    let shimClient = PodShim.Client(wrapping: grpcClient)

                    // setup メッセージを先頭に送り、続けて上りイベントを転送する。
                    // ExecSetup に stdin/stdout/stderr フラグは存在しない(vm-track の ExecSetup 定義より)。
                    let setup: ShimV1_ExecSetup = {
                        var s = ShimV1_ExecSetup()
                        s.containerID = params.containerName
                        s.command = params.command
                        s.tty = params.tty
                        return s
                    }()

                    let grpcRequest = GRPCCore.StreamingClientRequest<ShimV1_ExecClientMessage>(
                        metadata: [:]
                    ) { writer in
                        // 初回: setup
                        var setupMsg = ShimV1_ExecClientMessage()
                        setupMsg.setup = setup
                        try await writer.write(setupMsg)

                        // 以降: clientStream から転送
                        for await event in clientStream {
                            var msg = ShimV1_ExecClientMessage()
                            switch event {
                            case .stdin(let data):
                                msg.stdinChunk = data
                            case .resize(let rows, let cols):
                                var resize = ShimV1_ResizeEvent()
                                resize.rows = rows
                                resize.cols = cols
                                msg.resize = resize
                            case .stdinClose:
                                msg.stdinClose = true
                            }
                            try await writer.write(msg)
                        }
                    }

                    try await shimClient.exec(
                        request: grpcRequest,
                        serializer: GRPCProtobuf.ProtobufSerializer<ShimV1_ExecClientMessage>(),
                        deserializer: GRPCProtobuf.ProtobufDeserializer<ShimV1_ExecServerMessage>()
                    ) { response in
                        for try await msg in response.messages {
                            switch msg.payload {
                            case .stdoutChunk(let data):
                                serverContinuation.yield(.stdout(data))
                            case .stderrChunk(let data):
                                serverContinuation.yield(.stderr(data))
                            case .exitCode(let code):
                                serverContinuation.yield(.exitCode(code))
                                serverContinuation.finish()
                                return
                            case .none:
                                break
                            }
                        }
                    }
                }
            } catch {
                log.warning("exec gRPC error", metadata: ["uid": .string(podUID), "error": .string("\(error)")])
            }
        }

        return session
    }
}

// MARK: - ShimExecSession

/// `ExecSession` の実装。KubeletServer が保持して stdin/resize を shim に送る。
final class ShimExecSession: ExecSession, @unchecked Sendable {
    let serverEvents: AsyncStream<ExecServerEvent>
    private let clientContinuation: AsyncStream<ExecClientEvent>.Continuation
    private let logger: Logger

    init(
        clientContinuation: AsyncStream<ExecClientEvent>.Continuation,
        serverEvents: AsyncStream<ExecServerEvent>,
        logger: Logger
    ) {
        self.clientContinuation = clientContinuation
        self.serverEvents = serverEvents
        self.logger = logger
    }

    func send(_ event: ExecClientEvent) async {
        clientContinuation.yield(event)
    }

    func cancel() async {
        // clientContinuation を finish すると gRPC writer ループが終了し、
        // shim 側でストリームが閉じられてプロセスが終了する。
        clientContinuation.finish()
    }
}
