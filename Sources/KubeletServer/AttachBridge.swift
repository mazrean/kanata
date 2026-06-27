import Foundation
import HummingbirdWebSocket
import KanataCore
import Logging
import NIOCore
import NIOFoundationCompat

// MARK: - attach WebSocket bridge
//
// /attach/{ns}/{pod}/{container} — v5.channel.k8s.io
//
// [Constraint] vminitd has no API to reconnect PID1 stdin after the fact.
//   - stdout/stderr: tail the CRI logs already captured in M4 via LogReader.follow,
//     and stream them to ch1 (stdout) / ch2 (stderr).
//   - stdin (ch0):   **not supported**. ch0 is ignored.
//
// This constraint is documented in ADR-M5-attach.
//
// Supported query parameters:
//   stdin=true|false   (ignored)
//   stdout=true|false  (if false, ch1 is not sent)
//   stderr=true|false  (if false, ch2 is not sent)
//   tty=true|false     (whether CRI log is TTY output; does not affect ch1/ch2 switching)

/// Attach bridge that streams lines from LogReader to WebSocket v5 channels.
///
/// - Parameters:
///   - uid:           Pod UID
///   - containerName: Container name
///   - logsBaseDir:   Log base directory (`<base>/pods/<uid>/logs/<container>.log`)
///   - stdout:        Whether to send ch1 (stdout)
///   - stderr:        Whether to send ch2 (stderr)
///   - inbound:       WebSocket inbound stream (stdin is ignored)
///   - outbound:      WebSocket outbound writer
///   - logger:        Logger
func runAttachBridge(
    uid: String,
    containerName: String,
    logsBaseDir: String,
    stdout: Bool,
    stderr: Bool,
    inbound: WebSocketInboundStream,
    outbound: WebSocketOutboundWriter,
    logger: Logger
) async {
    let logFilePath = "\(logsBaseDir)/pods/\(uid)/logs/\(containerName).log"

    guard FileManager.default.fileExists(atPath: logFilePath) else {
        logger.warning(
            "attach: log file not found",
            metadata: ["path": .string(logFilePath)])
        // close with a status frame (exit 1)
        let errFrame = try? WebSocketCodec.statusFrame(.nonZeroExit(1))
        if let frameData = errFrame { try? await outbound.write(.binary(ByteBuffer(bytes: Array(frameData)))) }
        return
    }

    logger.info(
        "attach bridge started",
        metadata: [
            "uid": .string(uid), "container": .string(containerName),
            "stdout": .stringConvertible(stdout), "stderr": .stringConvertible(stderr),
        ])

    // Tail CRI logs with follow=true
    let query = ContainerLogsQuery(
        tailLines: nil,
        sinceSeconds: nil,
        sinceTime: nil,
        timestamps: false,
        previous: false,
        limitBytes: nil,
        follow: true
    )
    let reader = LogReader(logFilePath: logFilePath, logger: logger)

    // Drain inbound in a separate Task (stdin is ignored, but keep the WebSocket open)
    let drainTask = Task {
        do {
            for try await _ in inbound {}
        } catch {}
    }
    defer { drainTask.cancel() }

    // Convert the CRI log stream to channels and send
    for await line in reader.streamWithStream(query: query) {
        let channel: K8sChannel
        switch line.stream {
        case .stdout:
            guard stdout else { continue }
            channel = .stdout
        case .stderr:
            guard stderr else { continue }
            channel = .stderr
        }
        guard let payload = line.body.data(using: .utf8) else { continue }
        let frame = WebSocketCodec.encode(channel: channel, payload: payload)
        do {
            try await outbound.write(.binary(ByteBuffer(bytes: Array(frame))))
        } catch {
            // client disconnected
            break
        }
    }

    logger.info(
        "attach bridge done",
        metadata: ["uid": .string(uid), "container": .string(containerName)])
}
