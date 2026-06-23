// PodRuntimeImpl+ExecRunner.swift — ExecRunner protocol implementation
//
// Bridge between the WebSocket and the shim Exec gRPC bidi stream.
// KubeletServer calls ExecRunner; this file drives the shim's Exec RPC.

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

        // In in-process mode, run the exec client on the dedicated loopback ELG to avoid competing for the singleton ELG.
        let execELG: any EventLoopGroup = loopbackEventLoopGroup()

        // AsyncStream that bridges the upstream (KubeletServer→shim) direction.
        // The continuation is held by ShimExecSession and written to via send().
        let (clientStream, clientContinuation) = AsyncStream<ExecClientEvent>.makeStream()

        // AsyncStream for the downstream (shim→KubeletServer) direction.
        let (serverStream, serverContinuation) = AsyncStream<ExecServerEvent>.makeStream()

        let session = ShimExecSession(
            clientContinuation: clientContinuation,
            serverContinuation: serverContinuation,
            serverEvents: serverStream,
            logger: log
        )

        // Drive the gRPC bidi stream in a separate Task.
        // Finish serverContinuation when the Task completes (exit code received or cancelled).
        let drivingTask = Task<Void, Never> {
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

                    // Send the setup message first, then relay upstream events.
                    // ExecSetup has no stdin/stdout/stderr flags (per vm-track's ExecSetup definition).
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
                        // First message: setup
                        var setupMsg = ShimV1_ExecClientMessage()
                        setupMsg.setup = setup
                        try await writer.write(setupMsg)

                        // Subsequent messages: relay from clientStream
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

        session.setDrivingTask(drivingTask)
        return session
    }
}

// MARK: - ShimExecSession

/// `ExecSession` implementation. Held by KubeletServer to send stdin/resize events to the shim.
final class ShimExecSession: ExecSession, @unchecked Sendable {
    let serverEvents: AsyncStream<ExecServerEvent>
    private let clientContinuation: AsyncStream<ExecClientEvent>.Continuation
    private let serverContinuation: AsyncStream<ExecServerEvent>.Continuation
    private let logger: Logger

    // Lock guards both `cancelled` and `drivingTask` to prevent races between
    // cancel() and setDrivingTask(_:).
    private let lock = NSLock()
    private var cancelled = false
    private var drivingTask: Task<Void, Never>?

    init(
        clientContinuation: AsyncStream<ExecClientEvent>.Continuation,
        serverContinuation: AsyncStream<ExecServerEvent>.Continuation,
        serverEvents: AsyncStream<ExecServerEvent>,
        logger: Logger
    ) {
        self.clientContinuation = clientContinuation
        self.serverContinuation = serverContinuation
        self.serverEvents = serverEvents
        self.logger = logger
    }

    /// Called by `startExec` after creating the driving Task so the session can cancel it on teardown.
    /// Handles the race where cancel() may have already been called before the Task is assigned.
    func setDrivingTask(_ task: Task<Void, Never>) {
        lock.lock()
        let alreadyCancelled = cancelled
        if !alreadyCancelled {
            drivingTask = task
        }
        lock.unlock()
        // If cancel() already ran, cancel the task immediately outside the lock (no await needed).
        if alreadyCancelled {
            task.cancel()
        }
    }

    func send(_ event: ExecClientEvent) async {
        clientContinuation.yield(event)
    }

    /// Synchronous critical section: NSLock is unavailable from async contexts, so the
    /// locked state mutation is isolated here and called from the async `cancel()`.
    private func markCancelledAndTakeTask() -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        let t = drivingTask
        drivingTask = nil
        return t
    }

    func cancel() async {
        let t = markCancelledAndTakeTask()

        // Half-close the upstream writer loop (shim stdin).
        clientContinuation.finish()
        // Immediately unblock any consumer awaiting serverEvents — idempotent if already finished.
        serverContinuation.finish()
        // Cancel the gRPC streaming Task to release the shim unix-socket connection.
        t?.cancel()
    }
}
