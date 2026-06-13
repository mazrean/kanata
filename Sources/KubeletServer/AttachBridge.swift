import Foundation
import HummingbirdWebSocket
import KanataCore
import Logging
import NIOCore
import NIOFoundationCompat

// MARK: - attach WebSocket ブリッジ
//
// /attach/{ns}/{pod}/{container} — v5.channel.k8s.io
//
// 【制約】vminitd に PID1 stdin を後付けで再接続する API が存在しない。
//   - stdout/stderr: M4 でキャプチャ済みの CRI ログを LogReader.follow で tail し
//     ch1(stdout)/ch2(stderr) に流す。
//   - stdin(ch0):   **非対応**。ch0 は無視する。
//
// この制約は ADR-M5-attach に記録する。
//
// 対応するクエリパラメータ:
//   stdin=true|false   (無視)
//   stdout=true|false  (false なら ch1 を送らない)
//   stderr=true|false  (false なら ch2 を送らない)
//   tty=true|false     (CRI ログが TTY 出力かどうか。ch1/ch2 の切替に影響なし)

/// LogReader が返す行を WebSocket v5 チャンネルに流す attach ブリッジ。
///
/// - Parameters:
///   - uid:         Pod UID
///   - containerName: コンテナ名
///   - logsBaseDir: ログベースディレクトリ (`<base>/pods/<uid>/logs/<container>.log`)
///   - stdout:      ch1 (stdout) を送るか
///   - stderr:      ch2 (stderr) を送るか
///   - inbound:     WebSocket 受信ストリーム (stdin は無視)
///   - outbound:    WebSocket 送信先
///   - logger:      ロガー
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
        logger.warning("attach: log file not found",
                       metadata: ["path": .string(logFilePath)])
        // status フレーム (exit 1) でクローズ
        let errFrame = try? WebSocketCodec.statusFrame(.nonZeroExit(1))
        if let f = errFrame { try? await outbound.write(.binary(ByteBuffer(bytes: Array(f)))) }
        return
    }

    logger.info("attach bridge started",
                metadata: ["uid": .string(uid), "container": .string(containerName),
                           "stdout": .stringConvertible(stdout), "stderr": .stringConvertible(stderr)])

    // follow=true で CRI ログを tail する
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

    // inbound を別 Task で drain する(stdin は無視するが、WebSocket を開けたままにする)
    let drainTask = Task {
        do {
            for try await _ in inbound { }
        } catch { }
    }
    defer { drainTask.cancel() }

    // CRI ログストリームをチャンネルに変換して送出する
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
            // クライアント切断
            break
        }
    }

    logger.info("attach bridge done",
                metadata: ["uid": .string(uid), "container": .string(containerName)])
}
