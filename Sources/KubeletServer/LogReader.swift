import Foundation
import Logging

// MARK: - LogReader

/// Reads a CRI format log file and generates output according to `ContainerLogsQuery`.
///
/// Responsibilities:
///   - Read all file lines + parse CRI format
///   - Apply sinceDate / tailLines / limitBytes filters
///   - Format lines with optional timestamps
///   - Follow mode: detect new lines via kqueue/stat polling and stream them
public struct LogReader: Sendable {

    /// Host-side path to the log file
    public let logFilePath: String
    private let logger: Logger

    public init(logFilePath: String, logger: Logger) {
        self.logFilePath = logFilePath
        self.logger = logger
    }

    // MARK: - Non-follow read

    /// Reads the log file and returns filtered output lines (non-follow).
    ///
    /// - Parameters:
    ///   - query: Query parameters
    ///   - now: Reference time for sinceSeconds calculation (injectable for testing)
    /// - Returns: Array of output lines (each ending with `\n`)
    public func readAll(query: ContainerLogsQuery, now: Date = Date()) throws -> [String] {
        let content = try String(contentsOfFile: logFilePath, encoding: .utf8)
        let rawLines = content.components(separatedBy: "\n")

        // CRI parse + time filter
        let sinceDate = query.effectiveSinceDate(relativeTo: now)
        var entries: [CRILogEntry] = []
        for raw in rawLines {
            let trimmed = raw
            guard !trimmed.isEmpty else { continue }
            guard let entry = CRILogParser.parseLine(trimmed) else {
                // Skip lines that do not match CRI format (e.g., header lines)
                logger.debug("LogReader: skipping non-CRI line", metadata: ["line": .string(String(trimmed.prefix(80)))])
                continue
            }
            guard ContainerLogsFilter.passesTimeFilter(entry, sinceDate: sinceDate) else { continue }
            entries.append(entry)
        }

        // tailLines filter
        let filtered = ContainerLogsFilter.applyTailLines(entries, tailLines: query.tailLines)

        // Format
        let formatted = filtered.map { CRILogParser.formatEntry($0, includeTimestamp: query.timestamps) }

        // limitBytes filter
        return ContainerLogsFilter.applyLimitBytes(formatted, limitBytes: query.limitBytes)
    }

    // MARK: - Follow mode

    /// Returns the log as an AsyncStream. If `follow=true`, continues streaming new lines after EOF.
    ///
    /// Client disconnection is signaled by cancellation of the calling task.
    /// When cancelled, the `AsyncStream` terminates.
    ///
    /// - Parameters:
    ///   - query: Query parameters
    ///   - now: Reference time for sinceSeconds calculation
    /// - Returns: Async stream of formatted lines
    public func stream(query: ContainerLogsQuery, now: Date = Date()) -> AsyncStream<String> {
        AsyncStream { continuation in
            let task = Task {
                do {
                    try await self.streamLines(query: query, now: now, continuation: continuation)
                } catch is CancellationError {
                    // normal termination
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

    /// Returns the log as an AsyncStream of `CRILogEntry`.
    /// For use cases that require stdout/stderr channel separation, such as the attach bridge.
    ///
    /// If `follow=true`, continues streaming new lines after EOF.
    /// Terminates on cancellation.
    ///
    /// - Parameters:
    ///   - query: Query parameters (the timestamps flag is ignored)
    ///   - now:   Reference time for sinceSeconds calculation
    /// - Returns: Async stream of `CRILogEntry`
    public func streamWithStream(query: ContainerLogsQuery, now: Date = Date()) -> AsyncStream<CRILogEntry> {
        AsyncStream { continuation in
            let task = Task {
                do {
                    try await self.streamEntries(query: query, now: now, continuation: continuation)
                } catch is CancellationError {
                    // normal termination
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
        // --- Phase 1: Read existing lines ---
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

        // --- Phase 2: follow mode ---
        guard let fh = FileHandle(forReadingAtPath: logFilePath) else {
            logger.warning(
                "LogReader: streamEntries follow: cannot open file",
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
        // --- Phase 1: Read existing lines (same logic as non-follow) ---
        let existing = try readAll(query: query, now: now)
        for line in existing {
            try Task.checkCancellation()
            continuation.yield(line)
        }

        guard query.follow else { return }

        // --- Phase 2: follow mode — monitor new lines from the end of the file ---
        // Poll the file size and read new bytes as they are appended.
        // kqueue supports both Darwin and Linux but cannot be used directly from Foundation,
        // so stat polling (100ms interval) is used as an alternative (sufficient responsiveness).
        guard let fh = FileHandle(forReadingAtPath: logFilePath) else {
            logger.warning("LogReader: follow: cannot open file", metadata: ["path": .string(logFilePath)])
            return
        }
        defer { try? fh.close() }

        // Skip the portion already read in Phase 1
        let initialSize = (try? FileManager.default.attributesOfItem(atPath: logFilePath)[.size] as? Int) ?? 0
        try fh.seek(toOffset: UInt64(initialSize))

        let sinceDate = query.effectiveSinceDate(relativeTo: now)
        var bytesSent = existing.reduce(0) { $0 + $1.utf8.count }
        var partialLine = ""

        while !Task.isCancelled {
            try await Task.sleep(for: .milliseconds(100))
            try Task.checkCancellation()

            // Read new data. availableData is non-throwing (returns empty Data when the file is closed)
            let data = fh.availableData
            guard !data.isEmpty else { continue }

            guard let chunk = String(data: data, encoding: .utf8) else { continue }
            let combined = partialLine + chunk
            var lines = combined.components(separatedBy: "\n")
            // The last element is an incomplete line (before the newline); save it
            partialLine = lines.removeLast()

            for raw in lines {
                guard !raw.isEmpty else { continue }
                guard let entry = CRILogParser.parseLine(raw) else { continue }
                guard ContainerLogsFilter.passesTimeFilter(entry, sinceDate: sinceDate) else { continue }

                let formatted = CRILogParser.formatEntry(entry, includeTimestamp: query.timestamps)

                // limitBytes check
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
