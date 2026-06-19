// Sources/ClusterManager/LaunchdJobStatus.swift
//
// launchd ジョブの生死と最終終了コードを問い合わせ、crash-loop 判定に使うヘルパー。
// `launchctl print gui/<uid>/<label>` の出力をパースして `LaunchdJobStatus` を返す。
// `parse` は純粋関数なのでユニットテスト可能。`query` が実プロセス実行を担う。

import Foundation

/// launchd ジョブの特定時点の状態を表す。
///
/// `parse(_:)` か `query(label:userID:)` で生成する。
/// crash-loop の最終判定(複数回ポーリングして毎回 `hasFailed` か、等)は
/// 呼び出し側のループに委ねる。
public struct LaunchdJobStatus: Sendable {
    /// ジョブが現在稼働中であるか (`pid` 行が存在すれば `true`)。
    public let isRunning: Bool

    /// 現在の PID。停止中の場合は `nil`。
    public let pid: Int?

    /// 直近の終了コード。
    /// `last exit code = N` 行をパースした値。行がない場合や
    /// `(never exited)` などパース不可な場合は `nil`。
    public let lastExitCode: Int?

    /// デバッグ用に `launchctl print` の生出力を保持する。
    public let raw: String

    // MARK: - 判定

    /// `pid` が無く(= 今は走っていない)、かつ直近の終了コードが非ゼロなら `true`。
    ///
    /// crash-loop の「ある時点での失敗」判定に使う。
    /// 連続失敗かどうかの判断は呼び出し側のポーリングループが行う。
    public var hasFailed: Bool {
        !isRunning && (lastExitCode ?? 0) != 0
    }

    // MARK: - 生成

    /// `launchctl print` の出力文字列をパースして `LaunchdJobStatus` を返す。
    ///
    /// フォーマットは macOS バージョン依存なので、行頭/含有の緩いマッチで堅牢に処理する。
    /// 代表的な行:
    /// - `pid = 12345`         — 稼働中
    /// - `last exit code = 0`  — 正常終了
    /// - `last exit code = (never exited)` — 初回起動前/パース不可 → `nil` 扱い
    ///
    /// - Parameter output: `/bin/launchctl print gui/<uid>/<label>` の stdout 全文。
    /// - Returns: パース結果。
    public static func parse(_ output: String) -> LaunchdJobStatus {
        var pid: Int? = nil
        var lastExitCode: Int? = nil

        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // "pid = 12345" — 整数のみ有効
            if pid == nil, trimmed.hasPrefix("pid = ") {
                let value = trimmed.dropFirst("pid = ".count)
                    .trimmingCharacters(in: .whitespaces)
                if let n = Int(value) {
                    pid = n
                }
            }

            // "last exit code = N" — 整数のみ有効
            // "(never exited)" 等の非整数文字列は nil のまま
            if lastExitCode == nil, trimmed.contains("last exit code = ") {
                // "last exit code = " 以降を取り出す
                if let range = trimmed.range(of: "last exit code = ") {
                    let value = String(trimmed[range.upperBound...])
                        .trimmingCharacters(in: .whitespaces)
                    if let n = Int(value) {
                        lastExitCode = n
                    }
                }
            }
        }

        return LaunchdJobStatus(
            isRunning: pid != nil,
            pid: pid,
            lastExitCode: lastExitCode,
            raw: output
        )
    }

    /// `/bin/launchctl print gui/<uid>/<label>` を実行してジョブ状態を返す。
    ///
    /// - Parameters:
    ///   - label: launchd ジョブラベル (例: `"io.kanata.kanata.dev"`)。
    ///   - userID: 対象ユーザーの UID。通常は `getuid()` の値。
    /// - Returns: パース済み状態。ジョブ未登録など launchctl が非ゼロ終了した場合は `nil`。
    public static func query(label: String, userID: uid_t) -> LaunchdJobStatus? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = ["print", "gui/\(userID)/\(label)"]

        // stdout をキャプチャするため Pipe を使う
        let pipe = Pipe()
        proc.standardOutput = pipe
        // stderr は捨てる(未登録時の "Bad request." 等を抑制)
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return nil
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        // 非ゼロ終了 = ジョブ未登録など → nil を返す
        guard proc.terminationStatus == 0 else {
            return nil
        }

        let output = String(data: data, encoding: .utf8) ?? ""
        return parse(output)
    }
}
