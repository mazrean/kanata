import Foundation

// MARK: - MuxStream

/// A single multiplexed byte stream within a `MuxSession`.
///
/// `MuxSession.openStream()` creates instances; callers (e.g. `APIServerProxy`)
/// read arriving data via `dataStream` and write outbound data via `send(_:)`.
///
/// Lifecycle
/// ---------
/// 1. Caller reads from `dataStream` until it terminates.
/// 2. Caller calls `sendFin()` when it has no more data to write.
/// 3. `MuxSession` calls `finish()` when a FIN/RST arrives from the remote end,
///    or when the underlying tunnel process dies.
///
/// Thread-safety
/// -------------
/// `send` and `sendFin` are `async` and delegate to the parent session actor,
/// so they are safe to call from any context.  `deliver` and `finish` are
/// called exclusively from within the owning `MuxSession` actor.
@available(macOS 26.0, *)
final class MuxStream: Sendable {
    /// The stream identifier assigned by `MuxSession` (client-originated, odd).
    let id: UInt32

    /// An `AsyncStream` that yields each data chunk arriving from the remote end.
    /// The stream terminates (returns `nil` from `next()`) when the remote sends
    /// FIN/RST or when the tunnel process exits.
    let dataStream: AsyncStream<Data>

    // The continuation is `nonisolated(unsafe)` because it is written exactly
    // once at init time and thereafter only read — the AsyncStream runtime owns
    // the actual synchronisation.
    private nonisolated(unsafe) let continuation: AsyncStream<Data>.Continuation

    /// Closure that routes outbound frames back through the parent `MuxSession`.
    /// Kept as a closure (rather than a weak actor reference) so that
    /// `MuxStream` itself carries no generic parameter.
    private let sendFrame: @Sendable (UInt32, UInt8, Data) async -> Void

    // MARK: Init

    init(id: UInt32, sendFrame: @escaping @Sendable (UInt32, UInt8, Data) async -> Void) {
        self.id = id
        self.sendFrame = sendFrame
        let (stream, cont) = AsyncStream<Data>.makeStream()
        self.dataStream = stream
        self.continuation = cont
    }

    // MARK: Outbound API (caller → remote)

    /// Sends a DATA frame to the remote end.
    func send(_ data: Data) async {
        await sendFrame(id, MuxFrameFlags.data.rawValue, data)
    }

    /// Sends a FIN frame, signalling that no more data will be written to this stream.
    func sendFin() async {
        await sendFrame(id, MuxFrameFlags.fin.rawValue, Data())
    }

    // MARK: Inbound callbacks (called by MuxSession)

    /// Delivers an inbound data chunk to the `dataStream` consumer.
    ///
    /// Must be called from within the owning `MuxSession` actor's isolation context.
    func deliver(_ data: Data) {
        continuation.yield(data)
    }

    /// Terminates the `dataStream`, signalling EOF to the consumer.
    ///
    /// Idempotent — `AsyncStream.Continuation.finish()` is a no-op when called
    /// more than once, so it is safe for both the session shutdown path and the
    /// per-stream FIN/RST path to call this without coordination.
    ///
    /// Must be called from within the owning `MuxSession` actor's isolation context.
    func finish() {
        continuation.finish()
    }
}
