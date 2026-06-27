import Foundation
import NIOCore

// v5.channel.k8s.io WebSocket codec
//
// The first byte of a binary frame is the channel ID; the rest is the payload.
//
// Channel list:
//   0 = stdin       (client → server)
//   1 = stdout      (server → client)
//   2 = stderr      (server → client)
//   3 = error       (server → client): metav1.Status JSON
//   4 = resize      (bidirectional):   {"Width":<w>,"Height":<h>}
// 255 = StreamClose (bidirectional):   1-byte payload = the channel ID being closed

/// Channel ID for v5.channel.k8s.io
public enum K8sChannel: UInt8, Sendable {
    case stdin = 0
    case stdout = 1
    case stderr = 2
    case error = 3
    case resize = 4
    case streamClose = 255
}

/// Resize event
public struct ResizeEvent: Codable, Sendable {
    /// Number of columns
    public let width: UInt16
    /// Number of rows
    public let height: UInt16

    public init(width: UInt16, height: UInt16) {
        self.width = width
        self.height = height
    }

    // kubectl sends {"Width":<w>,"Height":<h>} — map lowercase Swift names to JSON keys.
    enum CodingKeys: String, CodingKey {
        case width = "Width"
        case height = "Height"
    }
}

/// metav1.Status JSON sent on ch3
public enum ExecStatus: Sendable {
    case success
    case nonZeroExit(Int32)
    /// M11-A: Authorization error. Sends a Failure notification on ch3 after WebSocket upgrade, then closes.
    case unauthorized
    case forbidden

    var jsonData: Data {
        get throws {
            switch self {
            case .success:
                let obj: [String: Any] = ["metadata": [:] as [String: Any], "status": "Success"]
                return try JSONSerialization.data(withJSONObject: obj)
            case .nonZeroExit(let code):
                let obj: [String: Any] = [
                    "status": "Failure",
                    "reason": "NonZeroExitCode",
                    "details": [
                        "causes": [
                            ["reason": "ExitCode", "message": "\(code)"]
                        ]
                    ] as [String: Any],
                ]
                return try JSONSerialization.data(withJSONObject: obj)
            case .unauthorized:
                let obj: [String: Any] = [
                    "kind": "Status",
                    "apiVersion": "v1",
                    "status": "Failure",
                    "message": "Unauthorized",
                    "reason": "Unauthorized",
                    "code": 401,
                ]
                return try JSONSerialization.data(withJSONObject: obj)
            case .forbidden:
                let obj: [String: Any] = [
                    "kind": "Status",
                    "apiVersion": "v1",
                    "status": "Failure",
                    "message": "Forbidden",
                    "reason": "Forbidden",
                    "code": 403,
                ]
                return try JSONSerialization.data(withJSONObject: obj)
            }
        }
    }
}

/// Utility for encoding/decoding v5.channel.k8s.io frames
public enum WebSocketCodec: Sendable {

    /// Builds the byte sequence of a binary frame from a channel ID and payload
    public static func encode(channel: K8sChannel, payload: Data) -> Data {
        var frame = Data(capacity: 1 + payload.count)
        frame.append(channel.rawValue)
        frame.append(contentsOf: payload)
        return frame
    }

    /// Reads the first byte of a binary frame and splits it into a channel and payload
    /// - Returns: `(channel, payload)`, or `nil` on an invalid format
    public static func decode(frame: Data) -> (channel: K8sChannel, payload: Data)? {
        guard !frame.isEmpty else { return nil }
        let rawChannel = frame[frame.startIndex]
        guard let channel = K8sChannel(rawValue: rawChannel) else { return nil }
        let payload = frame.dropFirst()
        return (channel, Data(payload))
    }

    /// Builds a StreamClose frame (payload = 1 byte: the channel ID to close)
    public static func streamCloseFrame(closingChannel: K8sChannel) -> Data {
        Data([K8sChannel.streamClose.rawValue, closingChannel.rawValue])
    }

    /// Builds a ch3 status frame
    public static func statusFrame(_ status: ExecStatus) throws -> Data {
        let json = try status.jsonData
        return encode(channel: .error, payload: json)
    }

    /// Builds a ch4 resize frame
    public static func resizeFrame(_ event: ResizeEvent) throws -> Data {
        let json = try JSONEncoder().encode(event)
        return encode(channel: .resize, payload: json)
    }
}
