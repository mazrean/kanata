import Foundation

// MARK: - CRI Log Format
//
// CRI log format (shared by containerd and cri-o):
//   <RFC3339Nano> <stream> <flags> <body>\n
//   example: 2026-06-13T03:51:03.123456789Z stdout F hello world\n
//
// Fields:
//   - RFC3339Nano: nanosecond-precision timestamp (UTC "Z" format)
//   - stream:      "stdout" or "stderr"
//   - flags:       "F" (full: single line) or "P" (partial: start/middle of a split line)
//   - body:        actual log text (does not include a trailing \n)

// MARK: - CRILogEntry

/// Represents one line of a CRI log file.
public struct CRILogEntry: Sendable {
    /// Log timestamp (UTC)
    public let timestamp: Date
    /// Stream type
    public let stream: Stream
    /// Partial flag (true = split line)
    public let partial: Bool
    /// Log body (the part after the timestamp and stream)
    public let body: String

    public enum Stream: String, Sendable {
        case stdout
        case stderr
    }
}

// MARK: - CRILogParser

/// Utility for parsing CRI format log lines.
public enum CRILogParser {

    /// Factory that creates a new ISO8601DateFormatter configured for CRI timestamps.
    /// Returns a fresh instance each call to avoid shared mutable state across threads.
    private static func makeCRIFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }

    /// Parses a single line and returns a `CRILogEntry`. Returns `nil` if the format does not match.
    public static func parseLine(_ line: String) -> CRILogEntry? {
        // At least 4 fields required: timestamp stream flags body
        // body may contain spaces, so split with maxSplits: 3
        let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count >= 3 else { return nil }

        let tsString = String(parts[0])
        let streamString = String(parts[1])
        let flagString = String(parts[2])
        let body = parts.count >= 4 ? String(parts[3]) : ""

        guard let ts = makeCRIFormatter().date(from: tsString) else { return nil }
        guard let stream = CRILogEntry.Stream(rawValue: streamString) else { return nil }
        let partial = flagString == "P"

        return CRILogEntry(timestamp: ts, stream: stream, partial: partial, body: body)
    }

    /// Converts a CRI entry to an output line in the format expected by kubectl.
    ///
    /// - Parameters:
    ///   - entry: Parsed CRI entry
    ///   - includeTimestamp: If true, prepends an RFC3339Nano timestamp to the line
    /// - Returns: Output line (with trailing \n)
    public static func formatEntry(_ entry: CRILogEntry, includeTimestamp: Bool) -> String {
        let prefix =
            includeTimestamp
            ? "\(makeCRIFormatter().string(from: entry.timestamp)) "
            : ""
        return "\(prefix)\(entry.body)\n"
    }
}

// MARK: - ContainerLogsQuery

/// Query parameters for the `/containerLogs` endpoint.
public struct ContainerLogsQuery: Sendable {
    /// Return only the last N lines (nil = all lines)
    public let tailLines: Int?
    /// Return only logs within the specified number of seconds (nil = no limit)
    public let sinceSeconds: Double?
    /// Return only logs since the specified time (nil = no limit)
    public let sinceTime: Date?
    /// If true, prepend a timestamp to each line
    public let timestamps: Bool
    /// Return logs from the previous container run (not implemented in M4: returns empty/404)
    public let previous: Bool
    /// Maximum number of bytes to return (nil = no limit)
    public let limitBytes: Int?
    /// If true, stream new lines as they are appended to the file end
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

    /// Computes the "oldest allowed timestamp" that the query applies.
    /// If both `sinceTime` and `sinceSeconds` are specified, the more recent one is used.
    public func effectiveSinceDate(relativeTo now: Date = Date()) -> Date? {
        var result: Date? = sinceTime
        if let ss = sinceSeconds {
            let date = now.addingTimeInterval(-ss)
            if let existing = result {
                result = max(existing, date)
            } else {
                result = date
            }
        }
        return result
    }
}

// MARK: - ContainerLogsFilter

/// Utility for applying query filters to CRI entries.
public enum ContainerLogsFilter {

    /// Determines whether an entry passes the time filter of `query`.
    ///
    /// - Parameters:
    ///   - entry: CRI entry
    ///   - sinceDate: Effective oldest allowed timestamp (nil = no limit)
    /// - Returns: true if the entry should be included in output
    public static func passesTimeFilter(_ entry: CRILogEntry, sinceDate: Date?) -> Bool {
        guard let since = sinceDate else { return true }
        return entry.timestamp >= since
    }

    /// Applies the `tailLines` filter to an array of CRI entries and returns the last N entries.
    /// Returns the full array if `tailLines` is nil.
    public static func applyTailLines(_ entries: [CRILogEntry], tailLines: Int?) -> ArraySlice<CRILogEntry> {
        guard let lineCount = tailLines else { return entries[entries.startIndex...] }
        let start = max(entries.startIndex, entries.endIndex - lineCount)
        return entries[start...]
    }

    /// Accumulator that truncates output once the byte count exceeds `limitBytes`.
    ///
    /// - Parameters:
    ///   - lines: Formatted output lines
    ///   - limitBytes: Maximum byte count (nil = no limit)
    /// - Returns: Array of lines that fit within the limit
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
