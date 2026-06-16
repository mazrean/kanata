import Foundation
import NIOCore

// v5.channel.k8s.io WebSocket コーデック
//
// binary frame の先頭 1 バイトがチャネル ID。残りがペイロード。
//
// チャネル一覧:
//   0 = stdin  (クライアント → サーバ)
//   1 = stdout (サーバ → クライアント)
//   2 = stderr (サーバ → クライアント)
//   3 = error  (サーバ → クライアント): metav1.Status JSON
//   4 = resize (双方向):               {"Width":<w>,"Height":<h>}
// 255 = StreamClose (双方向):          ペイロード 1 バイト = 閉じたチャネル ID

/// v5.channel.k8s.io のチャネル ID
public enum K8sChannel: UInt8, Sendable {
    case stdin       = 0
    case stdout      = 1
    case stderr      = 2
    case error       = 3
    case resize      = 4
    case streamClose = 255
}

/// リサイズイベント
public struct ResizeEvent: Codable, Sendable {
    /// 列数
    public let Width: UInt16
    /// 行数
    public let Height: UInt16

    public init(width: UInt16, height: UInt16) {
        self.Width = width
        self.Height = height
    }
}

/// ch3 で送る metav1.Status JSON
public enum ExecStatus: Sendable {
    case success
    case nonZeroExit(Int32)
    /// M11-A: 認可エラー。WebSocket upgrade 後に ch3 で Failure を通知して Close する。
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

/// v5.channel.k8s.io フレームをエンコード/デコードするユーティリティ
public enum WebSocketCodec: Sendable {

    /// チャネル ID + ペイロードから binary frame のバイト列を作る
    public static func encode(channel: K8sChannel, payload: Data) -> Data {
        var frame = Data(capacity: 1 + payload.count)
        frame.append(channel.rawValue)
        frame.append(contentsOf: payload)
        return frame
    }

    /// binary frame の先頭バイトを読んでチャネルとペイロードに分解する
    /// - Returns: `(channel, payload)` または不正フォーマット時は `nil`
    public static func decode(frame: Data) -> (channel: K8sChannel, payload: Data)? {
        guard !frame.isEmpty else { return nil }
        let rawChannel = frame[frame.startIndex]
        guard let channel = K8sChannel(rawValue: rawChannel) else { return nil }
        let payload = frame.dropFirst()
        return (channel, Data(payload))
    }

    /// StreamClose フレームを作る(ペイロード = 閉じるチャネル ID 1 バイト)
    public static func streamCloseFrame(closingChannel: K8sChannel) -> Data {
        Data([K8sChannel.streamClose.rawValue, closingChannel.rawValue])
    }

    /// ch3 ステータスフレームを作る
    public static func statusFrame(_ status: ExecStatus) throws -> Data {
        let json = try status.jsonData
        return encode(channel: .error, payload: json)
    }

    /// ch4 リサイズフレームを作る
    public static func resizeFrame(_ event: ResizeEvent) throws -> Data {
        let json = try JSONEncoder().encode(event)
        return encode(channel: .resize, payload: json)
    }
}
