// PodRuntimeImpl+ExecRunner.swift — ExecRunner protocol implementation
//
// Bridge between the WebSocket and the shim Exec gRPC bidi stream.
// KubeletServer calls ExecRunner; this file drives the shim's Exec RPC.
//
// Also contains execInPod (PodRuntime protocol) — a best-effort fire-and-collect
// exec helper used by PodController to inject guest routes after pod boot.

import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import KanataCore
import KanataShimAPI
import Logging
import NIOCore

// MARK: - PodRuntime.execInPod conformance

extension PodRuntimeImpl {
    /// Executes a command inside a running pod's container via the shim Exec RPC.
    ///
    /// Same mechanism as GatewayVM.execViaShim: opens a gRPC streaming Exec call over the
    /// pod's UDS shim socket (socketPath at runDir/<uid>.sock), sends ShimV1_ExecSetup, and
    /// collects exit code + stdout/stderr from the response stream.
    ///
    /// Returns nil when the pod's shim entry (and therefore its socket) is not found.
    /// Runs on the dedicated loopback ELG so it does not monopolise the singleton ELG.
    public func execInPod(uid: String, containerID: String, args: [String]) async throws -> PodExecResult? {
        guard let entry = runningShims[uid] else { return nil }
        let socketPath = entry.socketPath
        let elg = loopbackEventLoopGroup()

        return try await withGRPCClient(
            transport: .http2NIOPosix(
                target: .unixDomainSocket(path: socketPath),
                transportSecurity: .plaintext,
                eventLoopGroup: elg
            )
        ) { grpcClient in
            let client = PodShim.Client(wrapping: grpcClient)

            let setupMsg: ShimV1_ExecClientMessage = {
                var setup = ShimV1_ExecSetup()
                setup.containerID = containerID
                setup.processID = UUID().uuidString
                setup.command = args
                setup.env = ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"]
                setup.tty = false
                var msg = ShimV1_ExecClientMessage()
                msg.setup = setup
                return msg
            }()
            let closeMsg: ShimV1_ExecClientMessage = {
                var msg = ShimV1_ExecClientMessage()
                msg.stdinClose = true
                return msg
            }()

            let req = GRPCCore.StreamingClientRequest(of: ShimV1_ExecClientMessage.self) { writer in
                try await writer.write(setupMsg)
                try await writer.write(closeMsg)
            }

            return try await client.exec(request: req) { response in
                var stdoutData = Data()
                var stderrData = Data()
                var exitCode: Int32 = -1

                for try await msg in response.messages {
                    switch msg.payload {
                    case .stdoutChunk(let data):
                        stdoutData.append(data)
                    case .stderrChunk(let data):
                        stderrData.append(data)
                    case .exitCode(let code):
                        exitCode = code
                    case .none:
                        break
                    }
                }

                return PodExecResult(
                    exitCode: exitCode,
                    stdout: String(data: stdoutData, encoding: .utf8) ?? "",
                    stderr: String(data: stderrData, encoding: .utf8) ?? ""
                )
            }
        }
    }
}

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
                        var setup = ShimV1_ExecSetup()
                        setup.containerID = params.containerName
                        setup.command = params.command
                        setup.tty = params.tty
                        return setup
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
        let task = drivingTask
        drivingTask = nil
        return task
    }

    func cancel() async {
        let task = markCancelledAndTakeTask()

        // QA-2026-06-23 #3 (CRITICAL): cancel ordering is the real unlock for the proxy wedge.
        //
        // The driving Task runs a gRPC `StreamingClientRequest` whose producing closure writes to a
        // NIOAsyncWriter (created with finishOnDeinit: false by grpc-swift-nio-transport). That
        // writer MUST be finished via grpc-swift's normal completion path — i.e. the producing
        // closure must RETURN — before it deinits, otherwise NIOAsyncWriter's deinit hits
        // `preconditionFailure("Deinited NIOAsyncWriter without calling finish()")` (SIGTRAP) and the
        // whole kanata process crashes. The prior reap attempt cancelled the Task immediately, which
        // abandoned the producing closure mid-`write` and crashed exactly this way.
        //
        // Correct sequence:
        //   1. finish() the client upstream stream. This ends the producing closure's
        //      `for await event in clientStream` loop, so the closure returns normally and
        //      grpc-swift calls `stream.finish()` on the writer (graceful). The server side, having
        //      received stdin EOF, reaps its exec process (kanata-probe portforward self-exits),
        //      sends the exit code, and closes the response stream — so the driving Task's
        //      `withGRPCClient` block completes on its own and `serverContinuation.finish()` runs
        //      via its `defer`.
        clientContinuation.finish()
        //   2. Unblock any local consumer of serverEvents immediately (idempotent if the driving
        //      Task already finished it). This does not touch the gRPC writer.
        serverContinuation.finish()
        //   3. Give the driving Task a SHORT window to finish its producing closure (let the final
        //      buffered write drain so grpc-swift can call `stream.finish()` on the request writer),
        //      then cancel it. Cancellation here is SIGTRAP-safe regardless of the server's reap
        //      latency: by the time we cancel, `clientStream` is already finished, so the producing
        //      closure has returned (or is one drained write away from returning) and grpc-swift's
        //      `_processRequest` wraps it in `Result {}` and ALWAYS calls `stream.finish()` — the
        //      writer is never abandoned un-finished. We therefore do NOT need to block the caller
        //      for the full server reap window (C1 bounds the server to a few seconds anyway); a
        //      brief drain keeps the hot teardown path from stalling (M2).
        if let task {
            // Brief drain: race graceful completion against a short deadline so we don't hold the
            // teardown path open while the server runs its full reap grace. Safety does not depend
            // on the server finishing within this window (see note above).
            let drainNanos: UInt64 = 250_000_000  // 250ms
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await task.value }
                group.addTask { try? await Task.sleep(nanoseconds: drainNanos) }
                _ = await group.next()
                group.cancelAll()  // cancels only these waiter sub-tasks, not the driving Task task.
            }
            // If the driving Task is still running after the drain window, cancel it. Its producing
            // closure has already returned (clientStream finished above), so this cannot abandon an
            // un-finished writer; it only interrupts the response-message consumer, which is safe.
            if !task.isCancelled {
                task.cancel()
            }
        }
    }
}
