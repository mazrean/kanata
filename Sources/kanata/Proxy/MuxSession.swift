import Foundation
import KanataCore
import Logging

// MARK: - MuxSession

/// Manages a persistent `kanata-probe tcp-proxy` exec tunnel and multiplexes
/// many logical streams over it.
///
/// Architecture
/// ------------
/// - One `ExecSession` is held for the lifetime of this actor.
/// - A background `readTask` drains `session.serverEvents` and dispatches
///   decoded `MuxFrame` values to the correct `MuxStream`.
/// - Outbound frames are written via `session.send(.stdin(_:))`.  The entire
///   encoded frame is sent in a single call to guarantee atomicity inside the
///   gRPC/stdin transport.
/// - Client-originated stream IDs use odd numbers (starting at 1); the remote
///   process uses even numbers.  This avoids ID collisions without coordination.
///
/// Thread-safety
/// -------------
/// `MuxSession` is an `actor`; all mutable state (`streams`, `nextStreamID`,
/// `alive`, `deathContinuations`) is protected by actor isolation.  `MuxStream`
/// callbacks are dispatched back through `sendFrame(streamID:flags:data:)`,
/// which re-enters the actor safely.
@available(macOS 26.0, *)
actor MuxSession {

    // MARK: Private state

    private let session: any ExecSession
    private let logger: Logger
    private var streams: [UInt32: MuxStream] = [:]
    private var nextStreamID: UInt32 = 1   // odd IDs for client-originated streams
    private let frameReader = MuxFrameReader()
    private nonisolated(unsafe) var readTask: Task<Void, Never>?
    private var alive = true

    /// Pending continuations for callers of `waitUntilClosed()`.
    /// We keep a list so that multiple concurrent waiters all wake up.
    private var deathContinuations: [CheckedContinuation<Void, Never>] = []

    // MARK: Init / deinit

    init(session: any ExecSession, logger: Logger) {
        self.session = session
        self.logger = logger
        // Launch the read loop.  We must start it here rather than inside an
        // async method so that it begins draining stdout before the first
        // `openStream()` call.
        readTask = Task { [weak self] in
            guard let self else { return }
            await self.readLoop()
        }
    }

    // MARK: Public API

    /// `true` until the tunnel process exits or `shutdown()` is called.
    var isAlive: Bool { alive }

    /// Opens a new multiplexed stream and sends a SYN frame to the remote end.
    ///
    /// Returns `nil` if the session has already terminated.
    func openStream() async -> MuxStream? {
        guard alive else { return nil }

        let id = nextStreamID
        nextStreamID &+= 2   // wrapping add; stays odd

        // Capture `self` weakly so the closure doesn't extend the session's
        // lifetime beyond what the caller expects.
        let stream = MuxStream(id: id) { [weak self] streamID, flags, data in
            await self?.sendFrame(streamID: streamID, flags: flags, data: data)
        }
        streams[id] = stream

        // Announce the new stream to the remote process.
        await sendFrame(streamID: id, flags: MuxFrameFlags.syn.rawValue, data: Data())
        return stream
    }

    /// Closes a stream gracefully: sends FIN to the remote and removes the stream
    /// from the active table.  Does nothing if the stream is not registered
    /// (e.g. already closed by an inbound FIN/RST).
    func closeStream(_ id: UInt32) async {
        guard let stream = streams.removeValue(forKey: id) else { return }
        await sendFrame(streamID: id, flags: MuxFrameFlags.fin.rawValue, data: Data())
        stream.finish()
    }

    /// Suspends until the session terminates (either because the tunnel process
    /// exits or because `shutdown()` is called).  Returns immediately if the
    /// session is already dead.
    func waitUntilClosed() async {
        guard alive else { return }
        await withCheckedContinuation { cont in
            deathContinuations.append(cont)
        }
    }

    /// Forcefully shuts down the session: cancels the tunnel process, finishes
    /// all open streams, and wakes all `waitUntilClosed()` waiters.
    ///
    /// Idempotent — subsequent calls are no-ops.
    func shutdown() async {
        guard alive else { return }
        alive = false

        readTask?.cancel()
        readTask = nil

        for (_, stream) in streams {
            stream.finish()
        }
        streams.removeAll()

        await session.cancel()

        // Wake all pending waiters.
        let continuations = deathContinuations
        deathContinuations = []
        for cont in continuations {
            cont.resume()
        }
    }

    // MARK: Private — read loop

    private func readLoop() async {
        for await event in session.serverEvents {
            switch event {
            case .stdout(let data):
                let frames = frameReader.feed(data)
                for frame in frames {
                    handleIncomingFrame(frame)
                }

            case .exitCode(let code):
                logger.info(
                    "MuxSession: tunnel process exited",
                    metadata: ["exit_code": "\(code)"]
                )
                await shutdown()
                return

            case .stderr(let data):
                // Log stderr from the kanata-probe process for diagnostics but
                // do not treat it as a fatal condition on its own.
                if let text = String(data: data, encoding: .utf8) {
                    logger.debug("MuxSession: probe stderr", metadata: ["line": "\(text)"])
                }
            }
        }

        // `serverEvents` ended without delivering an `exitCode` event.
        // Treat this as an abnormal termination and clean up.
        if alive {
            logger.warning("MuxSession: serverEvents ended unexpectedly — shutting down")
            await shutdown()
        }
    }

    // MARK: Private — frame dispatch

    private func handleIncomingFrame(_ frame: MuxFrame) {
        let id = frame.streamID

        guard let stream = streams[id] else {
            // Unknown stream ID.  This can happen legitimately when a DATA or
            // FIN frame arrives after we have already removed the stream (e.g.
            // we sent RST).  Log at debug level and ignore.
            logger.debug(
                "MuxSession: frame for unknown stream — ignoring",
                metadata: ["stream_id": "\(id)", "flags": "\(frame.flags)"]
            )
            return
        }

        let isRST = frame.flags & MuxFrameFlags.rst.rawValue != 0
        let isFIN = frame.flags & MuxFrameFlags.fin.rawValue != 0

        if isRST {
            // Remote signalled an error on this stream.
            logger.debug("MuxSession: RST on stream \(id)")
            streams.removeValue(forKey: id)
            stream.finish()
            return
        }

        // Deliver payload first so the consumer sees data before EOF.
        if !frame.payload.isEmpty {
            stream.deliver(frame.payload)
        }

        if isFIN {
            // Graceful close from the remote end.
            streams.removeValue(forKey: id)
            stream.finish()
        }
    }

    // MARK: Private — outbound frames

    /// Encodes and sends a frame over the exec session's stdin channel.
    ///
    /// Sending the entire encoded blob in one `session.send(.stdin(_:))` call
    /// preserves frame boundaries in the gRPC transport.
    private func sendFrame(streamID: UInt32, flags: UInt8, data: Data) async {
        guard alive else { return }
        let frame = MuxFrame(streamID: streamID, flags: flags, payload: data)
        await session.send(.stdin(frame.encode()))
    }
}
