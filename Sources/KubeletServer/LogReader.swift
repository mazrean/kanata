import Foundation
import Logging

// MARK: - LogReader

/// CRI 形式ログファイルを読んで `ContainerLogsQuery` に従った出力を生成する。
///
/// 責務:
///   - ファイル全行読み込み + CRI パース
///   - sinceDate / tailLines / limitBytes フィルタ適用
///   - timestamps オプション付き行フォーマット
///   - follow モード: kqueue/stat ポーリングで新規行を検知してストリーム送出
public struct LogReader: Sendable {

    /// ログファイルのホスト側パス
    public let logFilePath: String
    private let logger: Logger

    public init(logFilePath: String, logger: Logger) {
        self.logFilePath = logFilePath
        self.logger = logger
    }

    // MARK: - Non-follow read

    /// ログファイルを読み込んでフィルタ済みの出力行を返す(non-follow)。
    ///
    /// - Parameters:
    ///   - query: クエリパラメータ
    ///   - now: sinceSeconds 計算の基準時刻(テスト用に注入可)
    /// - Returns: 出力行の配列(各行末尾に `\n` 付き)
    public func readAll(query: ContainerLogsQuery, now: Date = Date()) throws -> [String] {
        let content = try String(contentsOfFile: logFilePath, encoding: .utf8)
        let rawLines = content.components(separatedBy: "\n")

        // CRI パース + 時間フィルタ
        let sinceDate = query.effectiveSinceDate(relativeTo: now)
        var entries: [CRILogEntry] = []
        for raw in rawLines {
            let trimmed = raw
            guard !trimmed.isEmpty else { continue }
            guard let entry = CRILogParser.parseLine(trimmed) else {
                // CRI 形式でない行はスキップ(ヘッダ行など)
                logger.debug("LogReader: skipping non-CRI line", metadata: ["line": .string(String(trimmed.prefix(80)))])
                continue
            }
            guard ContainerLogsFilter.passesTimeFilter(entry, sinceDate: sinceDate) else { continue }
            entries.append(entry)
        }

        // tailLines フィルタ
        let filtered = ContainerLogsFilter.applyTailLines(entries, tailLines: query.tailLines)

        // フォーマット
        let formatted = filtered.map { CRILogParser.formatEntry($0, includeTimestamp: query.timestamps) }

        // limitBytes
        return ContainerLogsFilter.applyLimitBytes(formatted, limitBytes: query.limitBytes)
    }

    // MARK: - Follow mode

    /// ログを AsyncStream として返す。`follow=true` なら EOF 後も新規行をストリームし続ける。
    ///
    /// クライアント切断は呼び出し元タスクのキャンセルで通知される。
    /// キャンセルされたら `AsyncStream` が終了する。
    ///
    /// - Parameters:
    ///   - query: クエリパラメータ
    ///   - now: sinceSeconds 計算の基準時刻
    /// - Returns: フォーマット済み行の非同期ストリーム
    public func stream(query: ContainerLogsQuery, now: Date = Date()) -> AsyncStream<String> {
        AsyncStream { continuation in
            let task = Task {
                do {
                    try await self.streamLines(query: query, now: now, continuation: continuation)
                } catch is CancellationError {
                    // 正常終了
                } catch {
                    logger.warning("LogReader: stream error", metadata: ["error": .string("\(error)")])
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - Follow mode (entries)

    /// ログを `CRILogEntry` の AsyncStream として返す。
    /// attach ブリッジなど、stdout/stderr チャンネルの分離が必要な用途向け。
    ///
    /// `follow=true` なら EOF 後も新規行をストリームし続ける。
    /// キャンセルで終了する。
    ///
    /// - Parameters:
    ///   - query: クエリパラメータ(timestamps フラグは無視)
    ///   - now:   sinceSeconds 計算の基準時刻
    /// - Returns: `CRILogEntry` の非同期ストリーム
    public func streamWithStream(query: ContainerLogsQuery, now: Date = Date()) -> AsyncStream<CRILogEntry> {
        AsyncStream { continuation in
            let task = Task {
                do {
                    try await self.streamEntries(query: query, now: now, continuation: continuation)
                } catch is CancellationError {
                    // 正常終了
                } catch {
                    logger.warning("LogReader: streamWithStream error", metadata: ["error": .string("\(error)")])
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - Private

    private func streamEntries(
        query: ContainerLogsQuery,
        now: Date,
        continuation: AsyncStream<CRILogEntry>.Continuation
    ) async throws {
        // --- Phase 1: 既存行を読む ---
        let content = try String(contentsOfFile: logFilePath, encoding: .utf8)
        let rawLines = content.components(separatedBy: "\n")

        let sinceDate = query.effectiveSinceDate(relativeTo: now)
        var entries: [CRILogEntry] = []
        for raw in rawLines {
            guard !raw.isEmpty else { continue }
            guard let entry = CRILogParser.parseLine(raw) else { continue }
            guard ContainerLogsFilter.passesTimeFilter(entry, sinceDate: sinceDate) else { continue }
            entries.append(entry)
        }

        let filtered = ContainerLogsFilter.applyTailLines(entries, tailLines: query.tailLines)
        for entry in filtered {
            try Task.checkCancellation()
            continuation.yield(entry)
        }

        guard query.follow else { return }

        // --- Phase 2: follow モード ---
        guard let fh = FileHandle(forReadingAtPath: logFilePath) else {
            logger.warning("LogReader: streamEntries follow: cannot open file",
                           metadata: ["path": .string(logFilePath)])
            return
        }
        defer { try? fh.close() }

        let initialSize = (try? FileManager.default.attributesOfItem(atPath: logFilePath)[.size] as? Int) ?? 0
        try fh.seek(toOffset: UInt64(initialSize))

        var partialLine = ""

        while !Task.isCancelled {
            try await Task.sleep(for: .milliseconds(100))
            try Task.checkCancellation()

            let data = fh.availableData
            guard !data.isEmpty else { continue }
            guard let chunk = String(data: data, encoding: .utf8) else { continue }

            let combined = partialLine + chunk
            var lines = combined.components(separatedBy: "\n")
            partialLine = lines.removeLast()

            for raw in lines {
                guard !raw.isEmpty else { continue }
                guard let entry = CRILogParser.parseLine(raw) else { continue }
                guard ContainerLogsFilter.passesTimeFilter(entry, sinceDate: sinceDate) else { continue }
                try Task.checkCancellation()
                continuation.yield(entry)
            }
        }
    }

    private func streamLines(
        query: ContainerLogsQuery,
        now: Date,
        continuation: AsyncStream<String>.Continuation
    ) async throws {
        // --- Phase 1: 既存行を読む(non-follow と同じロジック) ---
        let existing = try readAll(query: query, now: now)
        for line in existing {
            try Task.checkCancellation()
            continuation.yield(line)
        }

        guard query.follow else { return }

        // --- Phase 2: follow モード — ファイル末尾から新規行を監視 ---
        // ファイルサイズをポーリングして新規バイトが追記されたら読む。
        // kqueue は Darwin/Linux 両対応だが Foundation から直接使えないため、
        // stat ポーリング(100ms 間隔)で代替する(十分な応答性)。
        guard let fh = FileHandle(forReadingAtPath: logFilePath) else {
            logger.warning("LogReader: follow: cannot open file", metadata: ["path": .string(logFilePath)])
            return
        }
        defer { try? fh.close() }

        // Phase 1 で読んだ部分はスキップ
        let initialSize = (try? FileManager.default.attributesOfItem(atPath: logFilePath)[.size] as? Int) ?? 0
        try fh.seek(toOffset: UInt64(initialSize))

        let sinceDate = query.effectiveSinceDate(relativeTo: now)
        var bytesSent = existing.reduce(0) { $0 + $1.utf8.count }
        var partialLine = ""

        while !Task.isCancelled {
            try await Task.sleep(for: .milliseconds(100))
            try Task.checkCancellation()

            // 新規データを読む。availableData は non-throwing(ファイルクローズ時は空 Data を返す)
            let data = fh.availableData
            guard !data.isEmpty else { continue }

            guard let chunk = String(data: data, encoding: .utf8) else { continue }
            let combined = partialLine + chunk
            var lines = combined.components(separatedBy: "\n")
            // 最後の要素は不完全行(改行前)として保存
            partialLine = lines.removeLast()

            for raw in lines {
                guard !raw.isEmpty else { continue }
                guard let entry = CRILogParser.parseLine(raw) else { continue }
                guard ContainerLogsFilter.passesTimeFilter(entry, sinceDate: sinceDate) else { continue }

                let formatted = CRILogParser.formatEntry(entry, includeTimestamp: query.timestamps)

                // limitBytes チェック
                if let limit = query.limitBytes {
                    let byteCount = formatted.utf8.count
                    if bytesSent + byteCount > limit { return }
                    bytesSent += byteCount
                }

                try Task.checkCancellation()
                continuation.yield(formatted)
            }
        }
    }
}
