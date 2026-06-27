import CNIOExtrasZlib
import Foundation
import Logging
import NIOCore
import NIOFoundationCompat

// MARK: - SPDY/3.1 minimal framer for portforward
//
// Kubelet portforward uses SPDY/3.1 multiplexed over a single connection.
// When ExtendWebSocketsToKubelet=true, that connection is a WebSocket where
// each binary message carries exactly one SPDY frame (raw bytes).
//
// Per portforward session:
//   client → server: SYN_STREAM (streamType=error, port=<N>)
//                    SYN_STREAM (streamType=data,  port=<N>)
//   server → client: SYN_REPLY  for each
//   client → server: DATA (data stream) — forwarded to podIP:port
//   server → client: DATA (data stream) — received from podIP:port
//   either side:     RST_STREAM or FIN flag on DATA — close

// MARK: - Constants

private let spdyVersion: UInt16 = 3

private enum SPDYFrameType: UInt16 {
    case synStream = 0x0001
    case synReply = 0x0002
    case rstStream = 0x0003
    case settings = 0x0004
    case ping = 0x0006
    case goAway = 0x0007
    case headers = 0x0008
    case windowUpdate = 0x0009
}

private enum SPDYFlags: UInt8 {
    case fin = 0x01
}

private enum SPDYRstStatus: UInt32 {
    case protocolError = 1
    case cancel = 6
}

// K8s portforward headers (from k8s.io/apimachinery/pkg/api/v1)
// SPDY/3 specifies lowercase header names. These are lowercase to match the lowercased() call in parseHeaderBlock.
let portforwardStreamTypeHeader = "streamtype"
let portforwardPortHeader = "port"
let portforwardStreamTypeData = "data"
let portforwardStreamTypeError = "error"
let portforwardRequestIDHeader = "requestid"

// MARK: - SPDY frame types (parsed)

enum SPDYFrame: Sendable {
    case synStream(streamID: UInt32, flags: UInt8, headers: [String: String])
    case synReply(streamID: UInt32, flags: UInt8, headers: [String: String])
    case rstStream(streamID: UInt32, status: UInt32)
    case data(streamID: UInt32, flags: UInt8, payload: Data)
    case settings
    case ping(id: UInt32)
    case goAway
    case windowUpdate(streamID: UInt32, delta: UInt32)
    case unknown
}

// MARK: - zlib inflate context (SPDY uses a persistent zlib stream)
//
// SPDY/3.1 header blocks are compressed with a single zlib stream,
// so a single decoder must be maintained for the entire connection.

final class SPDYHeaderDecompressor: @unchecked Sendable {
    private var stream = cnioextras_z_stream()
    private var initialized = false

    init() {}

    deinit {
        if initialized {
            cnioextras_z_inflateEnd(&stream)
        }
    }

    func decompress(_ compressed: Data) throws -> [String: String] {
        if !initialized {
            stream.zalloc = nil
            stream.zfree = nil
            stream.opaque = nil
            let rc = CNIOExtrasZlib_inflateInit2(&stream, 15)
            guard rc == CNIOEXTRAS_Z_OK else {
                throw SPDYError.zlibInitFailed(rc)
            }
            initialized = true
        }

        // Maximum output buffer (headers are typically a few KB)
        let outputCapacity = 65536
        var output = Data(count: outputCapacity)
        var written = 0

        try compressed.withUnsafeBytes { (src: UnsafeRawBufferPointer) throws in
            stream.next_in = UnsafeMutablePointer(mutating: src.bindMemory(to: UInt8.self).baseAddress!)
            stream.avail_in = UInt32(compressed.count)

            try output.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) throws in
                stream.next_out = dst.bindMemory(to: UInt8.self).baseAddress!
                stream.avail_out = UInt32(outputCapacity)

                let rc = cnioextras_z_inflate(&stream, CNIOEXTRAS_Z_SYNC_FLUSH)
                if rc == CNIOEXTRAS_Z_NEED_DICT {
                    // Set SPDY dictionary and retry
                    let dict = spdyHeaderDictionary
                    let dictRc = dict.withUnsafeBytes { dictPtr in
                        cnioextras_z_inflateSetDictionary(
                            &stream,
                            dictPtr.bindMemory(to: UInt8.self).baseAddress!,
                            UInt32(dict.count)
                        )
                    }
                    guard dictRc == CNIOEXTRAS_Z_OK else {
                        throw SPDYError.zlibSetDictFailed(dictRc)
                    }
                    stream.next_out = dst.bindMemory(to: UInt8.self).baseAddress!
                    stream.avail_out = UInt32(outputCapacity)
                    let rc2 = cnioextras_z_inflate(&stream, CNIOEXTRAS_Z_SYNC_FLUSH)
                    guard rc2 == CNIOEXTRAS_Z_OK || rc2 == CNIOEXTRAS_Z_BUF_ERROR else {
                        throw SPDYError.zlibInflateFailed(rc2)
                    }
                } else if rc != CNIOEXTRAS_Z_OK && rc != CNIOEXTRAS_Z_BUF_ERROR {
                    throw SPDYError.zlibInflateFailed(rc)
                }
                written = outputCapacity - Int(stream.avail_out)
            }
        }

        let decompressed = output.prefix(written)
        return try parseHeaderBlock(decompressed)
    }
}

// MARK: - Header block parsing (SPDY/3.1 name-value block)
//
// [4 bytes] num_headers (big endian uint32)
// For each header:
//   [4 bytes] name_length
//   [name_length bytes] name
//   [4 bytes] value_length
//   [value_length bytes] value(s) separated by \0

private func parseHeaderBlock(_ data: Data) throws -> [String: String] {
    guard data.count >= 4 else { throw SPDYError.invalidHeaderBlock }
    var pos = data.startIndex
    let numHeaders = data[pos...].readBEUInt32()
    pos += 4

    var headers: [String: String] = [:]
    for _ in 0..<numHeaders {
        guard pos + 4 <= data.endIndex else { throw SPDYError.invalidHeaderBlock }
        let nameLen = Int(data[pos...].readBEUInt32())
        pos += 4
        guard pos + nameLen <= data.endIndex else { throw SPDYError.invalidHeaderBlock }
        // SPDY/3 specifies lowercase header names; normalize with lowercased().
        let name = (String(data: data[pos..<(pos + nameLen)], encoding: .utf8) ?? "").lowercased()
        pos += nameLen

        guard pos + 4 <= data.endIndex else { throw SPDYError.invalidHeaderBlock }
        let valueLen = Int(data[pos...].readBEUInt32())
        pos += 4
        guard pos + valueLen <= data.endIndex else { throw SPDYError.invalidHeaderBlock }
        let value = String(data: data[pos..<(pos + valueLen)], encoding: .utf8) ?? ""
        pos += valueLen

        // Multiple values are \0-delimited; use only the first value here
        headers[name] = value.components(separatedBy: "\0").first ?? value
    }
    return headers
}

// MARK: - SPDY frame parsing

/// SPDYFrameParser converts a WebSocket binary stream into SPDY frames.
///
/// SPDY frames may not align with WebSocket message boundaries:
///   - A single WS message may contain multiple frames
///   - A single frame may be split across multiple WS messages
///
/// Supply received bytes via `feedAndParse(_:)` and receive a list of completed frames.
/// Incomplete frames are held in an internal buffer and processed on the next `feedAndParse` call.
///
/// Because SPDY header decompression uses a persistent zlib stream,
/// create one instance per connection and reuse it.
final class SPDYFrameParser: @unchecked Sendable {
    private let decompressor = SPDYHeaderDecompressor()
    /// Accumulation buffer for incomplete frames
    private var buffer = Data()
    private let logger: Logger

    init(logger: Logger) {
        self.logger = logger
    }

    /// Supplies a byte sequence and returns a list of completed SPDY frames.
    /// Frames that fail to parse are skipped (does not throw).
    func feedAndParse(_ incoming: Data) -> [SPDYFrame] {
        buffer.append(incoming)
        var results: [SPDYFrame] = []

        while !buffer.isEmpty {
            // Wait until 8 header bytes are available
            guard buffer.count >= 8 else { break }

            // Calculate frame length
            let isControl = (buffer[buffer.startIndex] & 0x80) != 0
            let payloadLength: Int

            if isControl {
                // Control frame: bytes[5..7] = 24-bit length
                payloadLength = Int(buffer[buffer.startIndex...].readBEUInt24At(offset: 5))
            } else {
                // Data frame: bytes[5..7] = 24-bit length
                payloadLength = Int(buffer[buffer.startIndex...].readBEUInt24At(offset: 5))
            }

            let totalLength = 8 + payloadLength
            guard buffer.count >= totalLength else {
                // Frame not yet complete — carry over to next call
                break
            }

            // Extract one complete frame
            let frameData = Data(buffer.prefix(totalLength))
            buffer.removeFirst(totalLength)

            // Parse
            do {
                results.append(try parseSingleFrame(frameData))
            } catch {
                logger.error(
                    "portforward: SPDY frame parse error",
                    metadata: [
                        "error": .string("\(error)"),
                        "frameLen": .stringConvertible(totalLength),
                        "firstBytes": .string(frameData.prefix(12).map { String(format: "%02x", $0) }.joined()),
                    ])
            }
        }

        return results
    }

    private func parseSingleFrame(_ raw: Data) throws -> SPDYFrame {
        guard raw.count >= 8 else { throw SPDYError.frameTooShort }

        let firstByte = raw[raw.startIndex]
        let isControl = (firstByte & 0x80) != 0

        if isControl {
            return try parseControlFrame(raw)
        } else {
            return parseDataFrame(raw)
        }
    }

    private func parseControlFrame(_ raw: Data) throws -> SPDYFrame {
        // [0-1] version (high bit stripped)
        // [2-3] type
        // [4]   flags
        // [5-7] length (24-bit)
        let frameType = raw[raw.startIndex...].readBEUInt16At(offset: 2)
        let flags = raw[raw.startIndex + 4]
        let length = raw[raw.startIndex...].readBEUInt24At(offset: 5)

        let payloadStart = raw.startIndex + 8
        guard raw.count >= 8 + Int(length) else { throw SPDYError.frameTooShort }
        let payload = raw[payloadStart..<(payloadStart + Int(length))]

        switch SPDYFrameType(rawValue: frameType) {
        case .synStream:
            // [0-3] streamId, [4-7] assocStreamId, [8-9] priority/slot, [10+] headers
            guard payload.count >= 10 else { throw SPDYError.invalidFrame }
            let streamID = payload[payload.startIndex...].readBEUInt32() & 0x7FFF_FFFF
            let headersData = payload.dropFirst(10)
            let headers = try decompressor.decompress(Data(headersData))
            return .synStream(streamID: streamID, flags: flags, headers: headers)

        case .synReply:
            // SPDY/3.1 SYN_REPLY payload: [4 streamId] [compressed headers]
            // moby/spdystream readSynReplyFrame: reads StreamId(4) then h.length-4 bytes of headers
            // There are no "unused 4 bytes" (do not confuse with SYN_STREAM)
            guard payload.count >= 4 else { throw SPDYError.invalidFrame }
            let streamID = payload[payload.startIndex...].readBEUInt32() & 0x7FFF_FFFF
            let headersData = payload.dropFirst(4)
            let headers = try decompressor.decompress(Data(headersData))
            return .synReply(streamID: streamID, flags: flags, headers: headers)

        case .rstStream:
            guard payload.count >= 8 else { throw SPDYError.invalidFrame }
            let streamID = payload[payload.startIndex...].readBEUInt32() & 0x7FFF_FFFF
            let status = payload[payload.startIndex...].readBEUInt32At(offset: 4)
            return .rstStream(streamID: streamID, status: status)

        case .settings:
            return .settings

        case .ping:
            guard payload.count >= 4 else { throw SPDYError.invalidFrame }
            let id = payload[payload.startIndex...].readBEUInt32()
            return .ping(id: id)

        case .goAway:
            return .goAway

        case .windowUpdate:
            guard payload.count >= 8 else { throw SPDYError.invalidFrame }
            let streamID = payload[payload.startIndex...].readBEUInt32() & 0x7FFF_FFFF
            let delta = payload[payload.startIndex...].readBEUInt32At(offset: 4) & 0x7FFF_FFFF
            return .windowUpdate(streamID: streamID, delta: delta)

        default:
            return .unknown
        }
    }

    private func parseDataFrame(_ raw: Data) -> SPDYFrame {
        // [0-3] streamId (bit31=0), [4] flags, [5-7] length (24-bit)
        let streamID = raw[raw.startIndex...].readBEUInt32() & 0x7FFF_FFFF
        let flags = raw[raw.startIndex + 4]
        let length = raw[raw.startIndex...].readBEUInt24At(offset: 5)
        let payloadStart = raw.startIndex + 8
        let end = payloadStart + Int(length)
        let payload = raw.count >= end ? Data(raw[payloadStart..<end]) : Data()
        return .data(streamID: streamID, flags: flags, payload: payload)
    }
}

// MARK: - SPDY frame serialization

enum SPDYFrameSerializer {

    // Sends a SYN_REPLY (headers is the already-compressed block)
    //
    // SPDY/3.1 SYN_REPLY payload: [4 streamId] [compressed headers]
    // moby/spdystream writeSynReplyFrame: StreamId(4) + headers, length = 4 + len(headers)
    // SYN_REPLY does not have fixed fields equivalent to SYN_STREAM's "assocStreamId+priority+slot".
    static func synReply(streamID: UInt32, compressedHeaders: Data) -> Data {
        // payload: [4 streamId] [compressed headers]
        var payload = Data(count: 4 + compressedHeaders.count)
        payload.writeBEUInt32(streamID, at: 0)
        payload.replaceSubrange(4..., with: compressedHeaders)

        return controlFrame(type: .synReply, flags: 0, payload: payload)
    }

    static func rstStream(streamID: UInt32, status: UInt32) -> Data {
        var payload = Data(count: 8)
        payload.writeBEUInt32(streamID, at: 0)
        payload.writeBEUInt32(status, at: 4)
        return controlFrame(type: .rstStream, flags: 0, payload: payload)
    }

    static func dataFrame(streamID: UInt32, flags: UInt8, payload: Data) -> Data {
        // [0-3] streamId, [4] flags, [5-7] length, [8+] data
        var frame = Data(count: 8 + payload.count)
        // streamId: high bit = 0 (data)
        frame.writeBEUInt32(streamID & 0x7FFF_FFFF, at: 0)
        frame[4] = flags
        let len = UInt32(payload.count)
        frame[5] = UInt8((len >> 16) & 0xFF)
        frame[6] = UInt8((len >> 8) & 0xFF)
        frame[7] = UInt8(len & 0xFF)
        frame.replaceSubrange(8..., with: payload)
        return frame
    }

    private static func controlFrame(type: SPDYFrameType, flags: UInt8, payload: Data) -> Data {
        // [0] 0x80, [1] version_lo=3, [2-3] type, [4] flags, [5-7] length, [8+] payload
        var frame = Data(count: 8 + payload.count)
        frame[0] = 0x80
        frame[1] = 0x03  // version 3
        let typeValue = type.rawValue
        frame[2] = UInt8((typeValue >> 8) & 0xFF)
        frame[3] = UInt8(typeValue & 0xFF)
        frame[4] = flags
        let len = UInt32(payload.count)
        frame[5] = UInt8((len >> 16) & 0xFF)
        frame[6] = UInt8((len >> 8) & 0xFF)
        frame[7] = UInt8(len & 0xFF)
        frame.replaceSubrange(8..., with: payload)
        return frame
    }
}

// MARK: - Header compressor (for SYN_REPLY)

final class SPDYHeaderCompressor: @unchecked Sendable {
    private var stream = cnioextras_z_stream()
    private var initialized = false

    init() {}

    deinit {
        if initialized {
            cnioextras_z_deflateEnd(&stream)
        }
    }

    func compress(_ headers: [String: String]) throws -> Data {
        if !initialized {
            stream.zalloc = nil
            stream.zfree = nil
            stream.opaque = nil
            let rc = CNIOExtrasZlib_deflateInit2(
                &stream,
                CNIOEXTRAS_Z_BEST_COMPRESSION,
                CNIOEXTRAS_Z_DEFLATED,
                15,
                8,
                CNIOEXTRAS_Z_DEFAULT_STRATEGY
            )
            guard rc == CNIOEXTRAS_Z_OK else {
                throw SPDYError.zlibInitFailed(rc)
            }
            // Set dictionary
            let dict = spdyHeaderDictionary
            let dictRc = dict.withUnsafeBytes { ptr in
                cnioextras_z_deflateSetDictionary(
                    &stream,
                    ptr.bindMemory(to: UInt8.self).baseAddress!,
                    UInt32(dict.count)
                )
            }
            guard dictRc == CNIOEXTRAS_Z_OK else {
                throw SPDYError.zlibSetDictFailed(dictRc)
            }
            initialized = true
        }

        let block = buildHeaderBlock(headers)
        let outputCapacity = block.count + 256
        var output = Data(count: outputCapacity)
        var written = 0

        try block.withUnsafeBytes { (src: UnsafeRawBufferPointer) throws in
            stream.next_in = UnsafeMutablePointer(mutating: src.bindMemory(to: UInt8.self).baseAddress!)
            stream.avail_in = UInt32(block.count)

            try output.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) throws in
                stream.next_out = dst.bindMemory(to: UInt8.self).baseAddress!
                stream.avail_out = UInt32(outputCapacity)
                let rc = cnioextras_z_deflate(&stream, CNIOEXTRAS_Z_SYNC_FLUSH)
                guard rc == CNIOEXTRAS_Z_OK || rc == CNIOEXTRAS_Z_BUF_ERROR else {
                    throw SPDYError.zlibDeflateFailed(rc)
                }
                written = outputCapacity - Int(stream.avail_out)
            }
        }

        return output.prefix(written)
    }

    private func buildHeaderBlock(_ headers: [String: String]) -> Data {
        var data = Data()
        // num_headers (4 bytes big endian)
        var count = UInt32(headers.count).bigEndian
        data.append(contentsOf: withUnsafeBytes(of: &count) { Array($0) })
        for (key, value) in headers {
            let keyBytes = Array(key.utf8)
            var keyLen = UInt32(keyBytes.count).bigEndian
            data.append(contentsOf: withUnsafeBytes(of: &keyLen) { Array($0) })
            data.append(contentsOf: keyBytes)
            let valBytes = Array(value.utf8)
            var valLen = UInt32(valBytes.count).bigEndian
            data.append(contentsOf: withUnsafeBytes(of: &valLen) { Array($0) })
            data.append(contentsOf: valBytes)
        }
        return data
    }
}

// MARK: - Errors

enum SPDYError: Error, Sendable {
    case frameTooShort
    case invalidFrame
    case invalidHeaderBlock
    case zlibInitFailed(Int32)
    case zlibSetDictFailed(Int32)
    case zlibInflateFailed(Int32)
    case zlibDeflateFailed(Int32)
}

// MARK: - Data extension helpers

extension DataProtocol {
    fileprivate func readBEUInt16At(offset: Int) -> UInt16 {
        let start = index(startIndex, offsetBy: offset)
        let high = UInt16(self[start])
        let low = UInt16(self[index(start, offsetBy: 1)])
        return (high << 8) | low
    }

    fileprivate func readBEUInt24At(offset: Int) -> UInt32 {
        let start = index(startIndex, offsetBy: offset)
        let byte0 = UInt32(self[start])
        let byte1 = UInt32(self[index(start, offsetBy: 1)])
        let byte2 = UInt32(self[index(start, offsetBy: 2)])
        return (byte0 << 16) | (byte1 << 8) | byte2
    }

    fileprivate func readBEUInt32At(offset: Int) -> UInt32 {
        let start = index(startIndex, offsetBy: offset)
        let byte0 = UInt32(self[start])
        let byte1 = UInt32(self[index(start, offsetBy: 1)])
        let byte2 = UInt32(self[index(start, offsetBy: 2)])
        let byte3 = UInt32(self[index(start, offsetBy: 3)])
        return (byte0 << 24) | (byte1 << 16) | (byte2 << 8) | byte3
    }

    fileprivate func readBEUInt32() -> UInt32 {
        readBEUInt32At(offset: 0)
    }

    fileprivate func readBEUInt16() -> UInt16 {
        readBEUInt16At(offset: 0)
    }
}

extension Data {
    fileprivate mutating func writeBEUInt32(_ value: UInt32, at offset: Int) {
        self[offset + 0] = UInt8((value >> 24) & 0xFF)
        self[offset + 1] = UInt8((value >> 16) & 0xFF)
        self[offset + 2] = UInt8((value >> 8) & 0xFF)
        self[offset + 3] = UInt8(value & 0xFF)
    }
}

// MARK: - SPDY header dictionary (from moby/spdystream / golang.org/x/net/spdy)
//
// Source: https://github.com/moby/spdystream/blob/master/spdy/dictionary.go
// Byte count: 1423 (corrected from a transcription error that had it as 1488)

let spdyHeaderDictionary = Data([
    // 1423 bytes — moby/spdystream spdy/dictionary.go (verbatim)
    0x00, 0x00, 0x00, 0x07, 0x6f, 0x70, 0x74, 0x69,
    0x6f, 0x6e, 0x73, 0x00, 0x00, 0x00, 0x04, 0x68,
    0x65, 0x61, 0x64, 0x00, 0x00, 0x00, 0x04, 0x70,
    0x6f, 0x73, 0x74, 0x00, 0x00, 0x00, 0x03, 0x70,
    0x75, 0x74, 0x00, 0x00, 0x00, 0x06, 0x64, 0x65,
    0x6c, 0x65, 0x74, 0x65, 0x00, 0x00, 0x00, 0x05,
    0x74, 0x72, 0x61, 0x63, 0x65, 0x00, 0x00, 0x00,
    0x06, 0x61, 0x63, 0x63, 0x65, 0x70, 0x74, 0x00,
    0x00, 0x00, 0x0e, 0x61, 0x63, 0x63, 0x65, 0x70,
    0x74, 0x2d, 0x63, 0x68, 0x61, 0x72, 0x73, 0x65,
    0x74, 0x00, 0x00, 0x00, 0x0f, 0x61, 0x63, 0x63,
    0x65, 0x70, 0x74, 0x2d, 0x65, 0x6e, 0x63, 0x6f,
    0x64, 0x69, 0x6e, 0x67, 0x00, 0x00, 0x00, 0x0f,
    0x61, 0x63, 0x63, 0x65, 0x70, 0x74, 0x2d, 0x6c,
    0x61, 0x6e, 0x67, 0x75, 0x61, 0x67, 0x65, 0x00,
    0x00, 0x00, 0x0d, 0x61, 0x63, 0x63, 0x65, 0x70,
    0x74, 0x2d, 0x72, 0x61, 0x6e, 0x67, 0x65, 0x73,
    0x00, 0x00, 0x00, 0x03, 0x61, 0x67, 0x65, 0x00,
    0x00, 0x00, 0x05, 0x61, 0x6c, 0x6c, 0x6f, 0x77,
    0x00, 0x00, 0x00, 0x0d, 0x61, 0x75, 0x74, 0x68,
    0x6f, 0x72, 0x69, 0x7a, 0x61, 0x74, 0x69, 0x6f,
    0x6e, 0x00, 0x00, 0x00, 0x0d, 0x63, 0x61, 0x63,
    0x68, 0x65, 0x2d, 0x63, 0x6f, 0x6e, 0x74, 0x72,
    0x6f, 0x6c, 0x00, 0x00, 0x00, 0x0a, 0x63, 0x6f,
    0x6e, 0x6e, 0x65, 0x63, 0x74, 0x69, 0x6f, 0x6e,
    0x00, 0x00, 0x00, 0x0c, 0x63, 0x6f, 0x6e, 0x74,
    0x65, 0x6e, 0x74, 0x2d, 0x62, 0x61, 0x73, 0x65,
    0x00, 0x00, 0x00, 0x10, 0x63, 0x6f, 0x6e, 0x74,
    0x65, 0x6e, 0x74, 0x2d, 0x65, 0x6e, 0x63, 0x6f,
    0x64, 0x69, 0x6e, 0x67, 0x00, 0x00, 0x00, 0x10,
    0x63, 0x6f, 0x6e, 0x74, 0x65, 0x6e, 0x74, 0x2d,
    0x6c, 0x61, 0x6e, 0x67, 0x75, 0x61, 0x67, 0x65,
    0x00, 0x00, 0x00, 0x0e, 0x63, 0x6f, 0x6e, 0x74,
    0x65, 0x6e, 0x74, 0x2d, 0x6c, 0x65, 0x6e, 0x67,
    0x74, 0x68, 0x00, 0x00, 0x00, 0x10, 0x63, 0x6f,
    0x6e, 0x74, 0x65, 0x6e, 0x74, 0x2d, 0x6c, 0x6f,
    0x63, 0x61, 0x74, 0x69, 0x6f, 0x6e, 0x00, 0x00,
    0x00, 0x0b, 0x63, 0x6f, 0x6e, 0x74, 0x65, 0x6e,
    0x74, 0x2d, 0x6d, 0x64, 0x35, 0x00, 0x00, 0x00,
    0x0d, 0x63, 0x6f, 0x6e, 0x74, 0x65, 0x6e, 0x74,
    0x2d, 0x72, 0x61, 0x6e, 0x67, 0x65, 0x00, 0x00,
    0x00, 0x0c, 0x63, 0x6f, 0x6e, 0x74, 0x65, 0x6e,
    0x74, 0x2d, 0x74, 0x79, 0x70, 0x65, 0x00, 0x00,
    0x00, 0x04, 0x64, 0x61, 0x74, 0x65, 0x00, 0x00,
    0x00, 0x04, 0x65, 0x74, 0x61, 0x67, 0x00, 0x00,
    0x00, 0x06, 0x65, 0x78, 0x70, 0x65, 0x63, 0x74,
    0x00, 0x00, 0x00, 0x07, 0x65, 0x78, 0x70, 0x69,
    0x72, 0x65, 0x73, 0x00, 0x00, 0x00, 0x04, 0x66,
    0x72, 0x6f, 0x6d, 0x00, 0x00, 0x00, 0x04, 0x68,
    0x6f, 0x73, 0x74, 0x00, 0x00, 0x00, 0x08, 0x69,
    0x66, 0x2d, 0x6d, 0x61, 0x74, 0x63, 0x68, 0x00,
    0x00, 0x00, 0x11, 0x69, 0x66, 0x2d, 0x6d, 0x6f,
    0x64, 0x69, 0x66, 0x69, 0x65, 0x64, 0x2d, 0x73,
    0x69, 0x6e, 0x63, 0x65, 0x00, 0x00, 0x00, 0x0d,
    0x69, 0x66, 0x2d, 0x6e, 0x6f, 0x6e, 0x65, 0x2d,
    0x6d, 0x61, 0x74, 0x63, 0x68, 0x00, 0x00, 0x00,
    0x08, 0x69, 0x66, 0x2d, 0x72, 0x61, 0x6e, 0x67,
    0x65, 0x00, 0x00, 0x00, 0x13, 0x69, 0x66, 0x2d,
    0x75, 0x6e, 0x6d, 0x6f, 0x64, 0x69, 0x66, 0x69,
    0x65, 0x64, 0x2d, 0x73, 0x69, 0x6e, 0x63, 0x65,
    0x00, 0x00, 0x00, 0x0d, 0x6c, 0x61, 0x73, 0x74,
    0x2d, 0x6d, 0x6f, 0x64, 0x69, 0x66, 0x69, 0x65,
    0x64, 0x00, 0x00, 0x00, 0x08, 0x6c, 0x6f, 0x63,
    0x61, 0x74, 0x69, 0x6f, 0x6e, 0x00, 0x00, 0x00,
    0x0c, 0x6d, 0x61, 0x78, 0x2d, 0x66, 0x6f, 0x72,
    0x77, 0x61, 0x72, 0x64, 0x73, 0x00, 0x00, 0x00,
    0x06, 0x70, 0x72, 0x61, 0x67, 0x6d, 0x61, 0x00,
    0x00, 0x00, 0x12, 0x70, 0x72, 0x6f, 0x78, 0x79,
    0x2d, 0x61, 0x75, 0x74, 0x68, 0x65, 0x6e, 0x74,
    0x69, 0x63, 0x61, 0x74, 0x65, 0x00, 0x00, 0x00,
    0x13, 0x70, 0x72, 0x6f, 0x78, 0x79, 0x2d, 0x61,
    0x75, 0x74, 0x68, 0x6f, 0x72, 0x69, 0x7a, 0x61,
    0x74, 0x69, 0x6f, 0x6e, 0x00, 0x00, 0x00, 0x05,
    0x72, 0x61, 0x6e, 0x67, 0x65, 0x00, 0x00, 0x00,
    0x07, 0x72, 0x65, 0x66, 0x65, 0x72, 0x65, 0x72,
    0x00, 0x00, 0x00, 0x0b, 0x72, 0x65, 0x74, 0x72,
    0x79, 0x2d, 0x61, 0x66, 0x74, 0x65, 0x72, 0x00,
    0x00, 0x00, 0x06, 0x73, 0x65, 0x72, 0x76, 0x65,
    0x72, 0x00, 0x00, 0x00, 0x02, 0x74, 0x65, 0x00,
    0x00, 0x00, 0x07, 0x74, 0x72, 0x61, 0x69, 0x6c,
    0x65, 0x72, 0x00, 0x00, 0x00, 0x11, 0x74, 0x72,
    0x61, 0x6e, 0x73, 0x66, 0x65, 0x72, 0x2d, 0x65,
    0x6e, 0x63, 0x6f, 0x64, 0x69, 0x6e, 0x67, 0x00,
    0x00, 0x00, 0x07, 0x75, 0x70, 0x67, 0x72, 0x61,
    0x64, 0x65, 0x00, 0x00, 0x00, 0x0a, 0x75, 0x73,
    0x65, 0x72, 0x2d, 0x61, 0x67, 0x65, 0x6e, 0x74,
    0x00, 0x00, 0x00, 0x04, 0x76, 0x61, 0x72, 0x79,
    0x00, 0x00, 0x00, 0x03, 0x76, 0x69, 0x61, 0x00,
    0x00, 0x00, 0x07, 0x77, 0x61, 0x72, 0x6e, 0x69,
    0x6e, 0x67, 0x00, 0x00, 0x00, 0x10, 0x77, 0x77,
    0x77, 0x2d, 0x61, 0x75, 0x74, 0x68, 0x65, 0x6e,
    0x74, 0x69, 0x63, 0x61, 0x74, 0x65, 0x00, 0x00,
    0x00, 0x06, 0x6d, 0x65, 0x74, 0x68, 0x6f, 0x64,
    0x00, 0x00, 0x00, 0x03, 0x67, 0x65, 0x74, 0x00,
    0x00, 0x00, 0x06, 0x73, 0x74, 0x61, 0x74, 0x75,
    0x73, 0x00, 0x00, 0x00, 0x06, 0x32, 0x30, 0x30,
    0x20, 0x4f, 0x4b, 0x00, 0x00, 0x00, 0x07, 0x76,
    0x65, 0x72, 0x73, 0x69, 0x6f, 0x6e, 0x00, 0x00,
    0x00, 0x08, 0x48, 0x54, 0x54, 0x50, 0x2f, 0x31,
    0x2e, 0x31, 0x00, 0x00, 0x00, 0x03, 0x75, 0x72,
    0x6c, 0x00, 0x00, 0x00, 0x06, 0x70, 0x75, 0x62,
    0x6c, 0x69, 0x63, 0x00, 0x00, 0x00, 0x0a, 0x73,
    0x65, 0x74, 0x2d, 0x63, 0x6f, 0x6f, 0x6b, 0x69,
    0x65, 0x00, 0x00, 0x00, 0x0a, 0x6b, 0x65, 0x65,
    0x70, 0x2d, 0x61, 0x6c, 0x69, 0x76, 0x65, 0x00,
    0x00, 0x00, 0x06, 0x6f, 0x72, 0x69, 0x67, 0x69,
    0x6e, 0x31, 0x30, 0x30, 0x31, 0x30, 0x31, 0x32,
    0x30, 0x31, 0x32, 0x30, 0x32, 0x32, 0x30, 0x35,
    0x32, 0x30, 0x36, 0x33, 0x30, 0x30, 0x33, 0x30,
    0x32, 0x33, 0x30, 0x33, 0x33, 0x30, 0x34, 0x33,
    0x30, 0x35, 0x33, 0x30, 0x36, 0x33, 0x30, 0x37,
    0x34, 0x30, 0x32, 0x34, 0x30, 0x35, 0x34, 0x30,
    0x36, 0x34, 0x30, 0x37, 0x34, 0x30, 0x38, 0x34,
    0x30, 0x39, 0x34, 0x31, 0x30, 0x34, 0x31, 0x31,
    0x34, 0x31, 0x32, 0x34, 0x31, 0x33, 0x34, 0x31,
    0x34, 0x34, 0x31, 0x35, 0x34, 0x31, 0x36, 0x34,
    0x31, 0x37, 0x35, 0x30, 0x32, 0x35, 0x30, 0x34,
    0x35, 0x30, 0x35, 0x32, 0x30, 0x33, 0x20, 0x4e,
    0x6f, 0x6e, 0x2d, 0x41, 0x75, 0x74, 0x68, 0x6f,
    0x72, 0x69, 0x74, 0x61, 0x74, 0x69, 0x76, 0x65,
    0x20, 0x49, 0x6e, 0x66, 0x6f, 0x72, 0x6d, 0x61,
    0x74, 0x69, 0x6f, 0x6e, 0x32, 0x30, 0x34, 0x20,
    0x4e, 0x6f, 0x20, 0x43, 0x6f, 0x6e, 0x74, 0x65,
    0x6e, 0x74, 0x33, 0x30, 0x31, 0x20, 0x4d, 0x6f,
    0x76, 0x65, 0x64, 0x20, 0x50, 0x65, 0x72, 0x6d,
    0x61, 0x6e, 0x65, 0x6e, 0x74, 0x6c, 0x79, 0x34,
    0x30, 0x30, 0x20, 0x42, 0x61, 0x64, 0x20, 0x52,
    0x65, 0x71, 0x75, 0x65, 0x73, 0x74, 0x34, 0x30,
    0x31, 0x20, 0x55, 0x6e, 0x61, 0x75, 0x74, 0x68,
    0x6f, 0x72, 0x69, 0x7a, 0x65, 0x64, 0x34, 0x30,
    0x33, 0x20, 0x46, 0x6f, 0x72, 0x62, 0x69, 0x64,
    0x64, 0x65, 0x6e, 0x34, 0x30, 0x34, 0x20, 0x4e,
    0x6f, 0x74, 0x20, 0x46, 0x6f, 0x75, 0x6e, 0x64,
    0x35, 0x30, 0x30, 0x20, 0x49, 0x6e, 0x74, 0x65,
    0x72, 0x6e, 0x61, 0x6c, 0x20, 0x53, 0x65, 0x72,
    0x76, 0x65, 0x72, 0x20, 0x45, 0x72, 0x72, 0x6f,
    0x72, 0x35, 0x30, 0x31, 0x20, 0x4e, 0x6f, 0x74,
    0x20, 0x49, 0x6d, 0x70, 0x6c, 0x65, 0x6d, 0x65,
    0x6e, 0x74, 0x65, 0x64, 0x35, 0x30, 0x33, 0x20,
    0x53, 0x65, 0x72, 0x76, 0x69, 0x63, 0x65, 0x20,
    0x55, 0x6e, 0x61, 0x76, 0x61, 0x69, 0x6c, 0x61,
    0x62, 0x6c, 0x65, 0x4a, 0x61, 0x6e, 0x20, 0x46,
    0x65, 0x62, 0x20, 0x4d, 0x61, 0x72, 0x20, 0x41,
    0x70, 0x72, 0x20, 0x4d, 0x61, 0x79, 0x20, 0x4a,
    0x75, 0x6e, 0x20, 0x4a, 0x75, 0x6c, 0x20, 0x41,
    0x75, 0x67, 0x20, 0x53, 0x65, 0x70, 0x74, 0x20,
    0x4f, 0x63, 0x74, 0x20, 0x4e, 0x6f, 0x76, 0x20,
    0x44, 0x65, 0x63, 0x20, 0x30, 0x30, 0x3a, 0x30,
    0x30, 0x3a, 0x30, 0x30, 0x20, 0x4d, 0x6f, 0x6e,
    0x2c, 0x20, 0x54, 0x75, 0x65, 0x2c, 0x20, 0x57,
    0x65, 0x64, 0x2c, 0x20, 0x54, 0x68, 0x75, 0x2c,
    0x20, 0x46, 0x72, 0x69, 0x2c, 0x20, 0x53, 0x61,
    0x74, 0x2c, 0x20, 0x53, 0x75, 0x6e, 0x2c, 0x20,
    0x47, 0x4d, 0x54, 0x63, 0x68, 0x75, 0x6e, 0x6b,
    0x65, 0x64, 0x2c, 0x74, 0x65, 0x78, 0x74, 0x2f,
    0x68, 0x74, 0x6d, 0x6c, 0x2c, 0x69, 0x6d, 0x61,
    0x67, 0x65, 0x2f, 0x70, 0x6e, 0x67, 0x2c, 0x69,
    0x6d, 0x61, 0x67, 0x65, 0x2f, 0x6a, 0x70, 0x67,
    0x2c, 0x69, 0x6d, 0x61, 0x67, 0x65, 0x2f, 0x67,
    0x69, 0x66, 0x2c, 0x61, 0x70, 0x70, 0x6c, 0x69,
    0x63, 0x61, 0x74, 0x69, 0x6f, 0x6e, 0x2f, 0x78,
    0x6d, 0x6c, 0x2c, 0x61, 0x70, 0x70, 0x6c, 0x69,
    0x63, 0x61, 0x74, 0x69, 0x6f, 0x6e, 0x2f, 0x78,
    0x68, 0x74, 0x6d, 0x6c, 0x2b, 0x78, 0x6d, 0x6c,
    0x2c, 0x74, 0x65, 0x78, 0x74, 0x2f, 0x70, 0x6c,
    0x61, 0x69, 0x6e, 0x2c, 0x74, 0x65, 0x78, 0x74,
    0x2f, 0x6a, 0x61, 0x76, 0x61, 0x73, 0x63, 0x72,
    0x69, 0x70, 0x74, 0x2c, 0x70, 0x75, 0x62, 0x6c,
    0x69, 0x63, 0x70, 0x72, 0x69, 0x76, 0x61, 0x74,
    0x65, 0x6d, 0x61, 0x78, 0x2d, 0x61, 0x67, 0x65,
    0x3d, 0x67, 0x7a, 0x69, 0x70, 0x2c, 0x64, 0x65,
    0x66, 0x6c, 0x61, 0x74, 0x65, 0x2c, 0x73, 0x64,
    0x63, 0x68, 0x63, 0x68, 0x61, 0x72, 0x73, 0x65,
    0x74, 0x3d, 0x75, 0x74, 0x66, 0x2d, 0x38, 0x63,
    0x68, 0x61, 0x72, 0x73, 0x65, 0x74, 0x3d, 0x69,
    0x73, 0x6f, 0x2d, 0x38, 0x38, 0x35, 0x39, 0x2d,
    0x31, 0x2c, 0x75, 0x74, 0x66, 0x2d, 0x2c, 0x2a,
    0x2c, 0x65, 0x6e, 0x71, 0x3d, 0x30, 0x2e,
])
