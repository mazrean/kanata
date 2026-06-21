import Foundation
import Testing
@testable import KubeletServer

@Suite("WebSocketCodec")
struct WebSocketCodecTests {

    // MARK: encode / decode roundtrip

    @Test("encode/decode roundtrip: stdout")
    func roundtripStdout() throws {
        let payload = Data("hello\n".utf8)
        let frame = WebSocketCodec.encode(channel: .stdout, payload: payload)
        let result = try #require(WebSocketCodec.decode(frame: frame))
        #expect(result.channel == .stdout)
        #expect(result.payload == payload)
    }

    @Test("encode/decode roundtrip: stdin")
    func roundtripStdin() throws {
        let payload = Data("input data".utf8)
        let frame = WebSocketCodec.encode(channel: .stdin, payload: payload)
        let result = try #require(WebSocketCodec.decode(frame: frame))
        #expect(result.channel == .stdin)
        #expect(result.payload == payload)
    }

    @Test("encode/decode roundtrip: stderr")
    func roundtripStderr() throws {
        let payload = Data("error output".utf8)
        let frame = WebSocketCodec.encode(channel: .stderr, payload: payload)
        let result = try #require(WebSocketCodec.decode(frame: frame))
        #expect(result.channel == .stderr)
        #expect(result.payload == payload)
    }

    @Test("encode with empty payload")
    func emptyPayload() throws {
        let frame = WebSocketCodec.encode(channel: .stdout, payload: Data())
        #expect(frame.count == 1)
        #expect(frame[frame.startIndex] == K8sChannel.stdout.rawValue)
        let result = try #require(WebSocketCodec.decode(frame: frame))
        #expect(result.channel == .stdout)
        #expect(result.payload.isEmpty)
    }

    @Test("decode returns nil for empty frame")
    func decodeEmptyFrame() {
        #expect(WebSocketCodec.decode(frame: Data()) == nil)
    }

    @Test("decode returns nil for unknown channel ID")
    func decodeUnknownChannel() {
        // channel 5 is undefined
        let frame = Data([5, 0x41])
        #expect(WebSocketCodec.decode(frame: frame) == nil)
    }

    // MARK: StreamClose frame

    @Test("StreamClose frame format")
    func streamCloseFrame() {
        let frame = WebSocketCodec.streamCloseFrame(closingChannel: .stdin)
        #expect(frame.count == 2)
        #expect(frame[frame.startIndex] == K8sChannel.streamClose.rawValue)     // 255
        #expect(frame[frame.startIndex.advanced(by: 1)] == K8sChannel.stdin.rawValue) // 0
    }

    @Test("StreamClose decode")
    func streamCloseDecode() throws {
        let frame = WebSocketCodec.streamCloseFrame(closingChannel: .stdin)
        let result = try #require(WebSocketCodec.decode(frame: frame))
        #expect(result.channel == .streamClose)
        #expect(result.payload.first == K8sChannel.stdin.rawValue)
    }

    // MARK: ch3 status frame

    @Test("status frame: success")
    func statusFrameSuccess() throws {
        let frame = try WebSocketCodec.statusFrame(.success)
        let result = try #require(WebSocketCodec.decode(frame: frame))
        #expect(result.channel == .error)
        let json = try #require(try? JSONSerialization.jsonObject(with: result.payload) as? [String: Any])
        #expect(json["status"] as? String == "Success")
    }

    @Test("status frame: nonZeroExit(3)")
    func statusFrameNonZero() throws {
        let frame = try WebSocketCodec.statusFrame(.nonZeroExit(3))
        let result = try #require(WebSocketCodec.decode(frame: frame))
        #expect(result.channel == .error)
        let json = try #require(try? JSONSerialization.jsonObject(with: result.payload) as? [String: Any])
        #expect(json["status"] as? String == "Failure")
        #expect(json["reason"] as? String == "NonZeroExitCode")
        let details = try #require(json["details"] as? [String: Any])
        let causes = try #require(details["causes"] as? [[String: Any]])
        #expect(causes.first?["reason"] as? String == "ExitCode")
        #expect(causes.first?["message"] as? String == "3")
    }

    // M11-A: ch3 metav1.Status authorization error frame

    @Test("status frame: unauthorized — code=401 reason=Unauthorized")
    func statusFrameUnauthorized() throws {
        let frame = try WebSocketCodec.statusFrame(.unauthorized)
        let result = try #require(WebSocketCodec.decode(frame: frame))
        #expect(result.channel == .error)
        let json = try #require(try? JSONSerialization.jsonObject(with: result.payload) as? [String: Any])
        #expect(json["kind"] as? String == "Status")
        #expect(json["apiVersion"] as? String == "v1")
        #expect(json["status"] as? String == "Failure")
        #expect(json["reason"] as? String == "Unauthorized")
        #expect(json["code"] as? Int == 401)
    }

    @Test("status frame: forbidden — code=403 reason=Forbidden")
    func statusFrameForbidden() throws {
        let frame = try WebSocketCodec.statusFrame(.forbidden)
        let result = try #require(WebSocketCodec.decode(frame: frame))
        #expect(result.channel == .error)
        let json = try #require(try? JSONSerialization.jsonObject(with: result.payload) as? [String: Any])
        #expect(json["kind"] as? String == "Status")
        #expect(json["apiVersion"] as? String == "v1")
        #expect(json["status"] as? String == "Failure")
        #expect(json["reason"] as? String == "Forbidden")
        #expect(json["code"] as? Int == 403)
    }

    // MARK: ch4 resize frame

    @Test("resize frame encode/decode")
    func resizeFrame() throws {
        let event = ResizeEvent(width: 80, height: 24)
        let frame = try WebSocketCodec.resizeFrame(event)
        let result = try #require(WebSocketCodec.decode(frame: frame))
        #expect(result.channel == .resize)
        let decoded = try JSONDecoder().decode(ResizeEvent.self, from: result.payload)
        #expect(decoded.Width == 80)
        #expect(decoded.Height == 24)
    }

    // MARK: channel ID boundary values

    @Test("channel rawValue: stdin=0 stdout=1 stderr=2 error=3 resize=4 streamClose=255")
    func channelRawValues() {
        #expect(K8sChannel.stdin.rawValue == 0)
        #expect(K8sChannel.stdout.rawValue == 1)
        #expect(K8sChannel.stderr.rawValue == 2)
        #expect(K8sChannel.error.rawValue == 3)
        #expect(K8sChannel.resize.rawValue == 4)
        #expect(K8sChannel.streamClose.rawValue == 255)
    }
}
