import Foundation

// MARK: - CRI Log Format
//
// CRI ログ形式(containerd / cri-o 共通):
//   <RFC3339Nano> <stream> <flags> <body>\n
//   例: 2026-06-13T03:51:03.123456789Z stdout F hello world\n
//
// フィールド:
//   - RFC3339Nano: ナノ秒精度のタイムスタンプ(UTC "Z" 形式)
//   - stream:      "stdout" または "stderr"
//   - flags:       "F"(full: 単一行) または "P"(partial: 複数行に分割された行の先頭/中間)
//   - body:        実際のログテキスト(末尾に \n を含まない)

// MARK: - CRILogEntry

/// CRI ログファイルの 1 行を表す。
public struct CRILogEntry: Sendable {
    /// ログのタイムスタンプ(UTC)
    public let timestamp: Date
    /// ストリーム種別
    public let stream: Stream
    /// partial フラグ(true = 分割行)
    public let partial: Bool
    /// ログ本文(タイムスタンプ/stream を除いた部分)
    public let body: String

    public enum Stream: String, Sendable {
        case stdout
        case stderr
    }
}

// MARK: - CRILogParser

/// CRI 形式ログ行をパースするユーティリティ。
public enum CRILogParser {

    /// タイムスタンプのパーサ。ISO8601DateFormatter は Sendable 非準拠だが一度設定後は読み取り専用。
    nonisolated(unsafe) private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// 1 行をパースして `CRILogEntry` を返す。形式が合わなければ `nil`。
    public static func parseLine(_ line: String) -> CRILogEntry? {
        // 最低でも 4 フィールド(timestamp stream flags body)
        // body にスペースが含まれるため split(separator:maxSplits:) で 3 分割
        let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count >= 3 else { return nil }

        let tsString = String(parts[0])
        let streamString = String(parts[1])
        let flagString = String(parts[2])
        let body = parts.count >= 4 ? String(parts[3]) : ""

        guard let ts = isoFormatter.date(from: tsString) else { return nil }
        guard let stream = CRILogEntry.Stream(rawValue: streamString) else { return nil }
        let partial = flagString == "P"

        return CRILogEntry(timestamp: ts, stream: stream, partial: partial, body: body)
    }

    /// CRI エントリを kubectl が期待する出力行に変換する。
    ///
    /// - Parameters:
    ///   - entry: パース済みの CRI エントリ
    ///   - includeTimestamp: true なら行頭に RFC3339Nano タイムスタンプを付加
    /// - Returns: 出力行(末尾 \n 付き)
    public static func formatEntry(_ entry: CRILogEntry, includeTimestamp: Bool) -> String {
        let prefix = includeTimestamp
            ? "\(isoFormatter.string(from: entry.timestamp)) "
            : ""
        return "\(prefix)\(entry.body)\n"
    }
}

// MARK: - ContainerLogsQuery

/// `/containerLogs` エンドポイントのクエリパラメータ。
public struct ContainerLogsQuery: Sendable {
    /// 末尾 N 行のみ返す(nil = 全行)
    public let tailLines: Int?
    /// 指定秒数以内のログのみ(nil = 制限なし)
    public let sinceSeconds: Double?
    /// 指定時刻以降のログのみ(nil = 制限なし)
    public let sinceTime: Date?
    /// true なら行頭にタイムスタンプを付加
    public let timestamps: Bool
    /// 前のコンテナ実行のログを返す(M4 では未実装: 空/404 を返す)
    public let previous: Bool
    /// 返すバイト数上限(nil = 制限なし)
    public let limitBytes: Int?
    /// true ならストリーミング(ファイル末尾に新規行を追い続ける)
    public let follow: Bool

    public init(
        tailLines: Int? = nil,
        sinceSeconds: Double? = nil,
        sinceTime: Date? = nil,
        timestamps: Bool = false,
        previous: Bool = false,
        limitBytes: Int? = nil,
        follow: Bool = false
    ) {
        self.tailLines = tailLines
        self.sinceSeconds = sinceSeconds
        self.sinceTime = sinceTime
        self.timestamps = timestamps
        self.previous = previous
        self.limitBytes = limitBytes
        self.follow = follow
    }

    /// クエリが適用する「最も古い許容タイムスタンプ」を計算する。
    /// `sinceTime` と `sinceSeconds` の両方が指定された場合は新しい方を採用する。
    public func effectiveSinceDate(relativeTo now: Date = Date()) -> Date? {
        var result: Date? = sinceTime
        if let ss = sinceSeconds {
            let d = now.addingTimeInterval(-ss)
            if let existing = result {
                result = max(existing, d)
            } else {
                result = d
            }
        }
        return result
    }
}

// MARK: - ContainerLogsFilter

/// CRI エントリに対してクエリフィルタを適用するユーティリティ。
public enum ContainerLogsFilter {

    /// エントリが `query` の時間フィルタを通過するか判定する。
    ///
    /// - Parameters:
    ///   - entry: CRI エントリ
    ///   - sinceDate: 有効な最古タイムスタンプ(nil = 制限なし)
    /// - Returns: true なら出力対象
    public static func passesTimeFilter(_ entry: CRILogEntry, sinceDate: Date?) -> Bool {
        guard let since = sinceDate else { return true }
        return entry.timestamp >= since
    }

    /// CRI エントリの配列に `tailLines` フィルタを適用して末尾 N 件を返す。
    /// `tailLines` が nil の場合はそのまま返す。
    public static func applyTailLines(_ entries: [CRILogEntry], tailLines: Int?) -> ArraySlice<CRILogEntry> {
        guard let n = tailLines else { return entries[entries.startIndex...] }
        let start = max(entries.startIndex, entries.endIndex - n)
        return entries[start...]
    }

    /// 出力バイト数が `limitBytes` を超えたら打ち切るためのアキュムレータ。
    ///
    /// - Parameters:
    ///   - lines: フォーマット済み出力行
    ///   - limitBytes: 上限バイト数(nil = 制限なし)
    /// - Returns: 上限内に収まる行の配列
    public static func applyLimitBytes(_ lines: [String], limitBytes: Int?) -> [String] {
        guard let limit = limitBytes else { return lines }
        var accumulated = 0
        var result: [String] = []
        for line in lines {
            let byteCount = line.utf8.count
            if accumulated + byteCount > limit { break }
            accumulated += byteCount
            result.append(line)
        }
        return result
    }
}
