import Foundation

// MARK: - MuxFrameFlags

enum MuxFrameFlags: UInt8 {
    case data = 0x00
    case syn  = 0x01
    case fin  = 0x02
    case rst  = 0x04
}

// MARK: - MuxFrame

/// A single frame in the multiplexing wire protocol.
///
/// Wire layout (9-byte header followed by payload):
/// ```
///  0                   1                   2                   3
///  0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// |                          stream_id (BE)                        |
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// |     flags     |                  length (BE)                   |
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// |    length (continued)         |        payload …              |
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// ```
struct MuxFrame {
    let streamID: UInt32
    let flags: UInt8
    let payload: Data

    /// Total byte count of the fixed-size header.
    static let headerSize = 9

    /// Encodes this frame into a single contiguous `Data` blob.
    /// The entire blob must be written as one unit to preserve frame atomicity.
    func encode() -> Data {
        var data = Data(capacity: Self.headerSize + payload.count)
        withUnsafeBytes(of: streamID.bigEndian) { data.append(contentsOf: $0) }
        data.append(flags)
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }
}

// MARK: - MuxFrameReader

/// Reassembles complete `MuxFrame` values from an arbitrary stream of `Data` chunks.
///
/// The reader accumulates bytes in an internal buffer and emits complete frames
/// only when both the header *and* the full payload are available.  Callers may
/// feed zero-length chunks safely; they are ignored without allocation.
///
/// Thread-safety: **not** thread-safe.  The owning `MuxSession` actor serialises
/// all calls, so no additional locking is required here.
final class MuxFrameReader: @unchecked Sendable {
    private var buffer = Data()

    /// Feed raw bytes into the reader and return every complete frame that can
    /// be assembled from the accumulated data.
    ///
    /// Remaining bytes (partial header or partial payload) are retained and
    /// will be combined with the next `feed(_:)` call.
    func feed(_ data: Data) -> [MuxFrame] {
        guard !data.isEmpty else { return [] }
        buffer.append(data)

        var frames: [MuxFrame] = []

        // Parse as many complete frames as the buffer holds.
        while true {
            // Need at least the fixed header before we can read anything.
            guard buffer.count >= MuxFrame.headerSize else { break }

            // Decode header fields using loadUnaligned — ARM64 traps on
            // misaligned UInt32 loads, and offset 5 (flags=1 byte) is never
            // 4-byte aligned.
            let streamID: UInt32 = buffer.withUnsafeBytes { ptr in
                UInt32(bigEndian: ptr.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            }
            let flags: UInt8 = buffer[buffer.startIndex + 4]
            let length: UInt32 = buffer.withUnsafeBytes { ptr in
                UInt32(bigEndian: ptr.loadUnaligned(fromByteOffset: 5, as: UInt32.self))
            }

            let totalSize = MuxFrame.headerSize + Int(length)

            // Wait until the full payload has arrived.
            guard buffer.count >= totalSize else { break }

            let payloadStart = buffer.startIndex + MuxFrame.headerSize
            let payloadEnd   = buffer.startIndex + totalSize
            let payload = buffer.subdata(in: payloadStart..<payloadEnd)

            frames.append(MuxFrame(streamID: streamID, flags: flags, payload: payload))

            // Discard the consumed frame.  Reassign rather than removeSubrange
            // so that the buffer always has a zero-based startIndex, which keeps
            // the withUnsafeBytes offset arithmetic above correct.
            if totalSize == buffer.count {
                buffer = Data()
            } else {
                buffer = Data(buffer[payloadEnd...])
            }
        }

        return frames
    }
}
