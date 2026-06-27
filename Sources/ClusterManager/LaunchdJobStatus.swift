// Sources/ClusterManager/LaunchdJobStatus.swift
//
// Helper for querying launchd job liveness and last exit code, used for crash-loop detection.
// Parses `launchctl print gui/<uid>/<label>` output and returns `LaunchdJobStatus`.
// `parse` is a pure function and therefore unit-testable. `query` handles actual process execution.

import Foundation

/// Represents the state of a launchd job at a specific point in time.
///
/// Created by `parse(_:)` or `query(label:userID:)`.
/// The final crash-loop determination (e.g., checking whether `hasFailed` on every poll across
/// multiple attempts) is delegated to the caller's polling loop.
public struct LaunchdJobStatus: Sendable {
    /// Whether the job is currently running (`true` if a `pid` line is present).
    public let isRunning: Bool

    /// Current PID. `nil` when the job is stopped.
    public let pid: Int?

    /// Last exit code.
    /// Parsed from the `last exit code = N` line. `nil` if the line is absent or
    /// unparseable (e.g., `(never exited)`).
    public let lastExitCode: Int?

    /// Retains the raw `launchctl print` output for debugging.
    public let raw: String

    // MARK: - Evaluation

    /// `true` if there is no `pid` (= not currently running) and the last exit code is non-zero.
    ///
    /// Used for the "failed at a given point in time" determination for crash-loop detection.
    /// Whether the failures are consecutive is determined by the caller's polling loop.
    public var hasFailed: Bool {
        !isRunning && (lastExitCode ?? 0) != 0
    }

    // MARK: - Construction

    /// Parses the output string from `launchctl print` and returns a `LaunchdJobStatus`.
    ///
    /// Because the format is macOS version-dependent, matching is done loosely
    /// (prefix/contains) for robustness. Representative lines:
    /// - `pid = 12345`         — running
    /// - `last exit code = 0`  — exited normally
    /// - `last exit code = (never exited)` — before first launch / unparseable -> treated as `nil`
    ///
    /// - Parameter output: Full stdout of `/bin/launchctl print gui/<uid>/<label>`.
    /// - Returns: Parse result.
    public static func parse(_ output: String) -> LaunchdJobStatus {
        var pid: Int?
        var lastExitCode: Int?

        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // "pid = 12345" — only valid if it parses as an integer
            if pid == nil, trimmed.hasPrefix("pid = ") {
                let value = trimmed.dropFirst("pid = ".count)
                    .trimmingCharacters(in: .whitespaces)
                if let number = Int(value) {
                    pid = number
                }
            }

            // "last exit code = N" — only valid if it parses as an integer
            // Non-integer strings like "(never exited)" remain nil
            if lastExitCode == nil, trimmed.contains("last exit code = ") {
                // Extract everything after "last exit code = "
                if let range = trimmed.range(of: "last exit code = ") {
                    let value = String(trimmed[range.upperBound...])
                        .trimmingCharacters(in: .whitespaces)
                    if let number = Int(value) {
                        lastExitCode = number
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

    /// Runs `/bin/launchctl print gui/<uid>/<label>` and returns the job status.
    ///
    /// - Parameters:
    ///   - label: launchd job label (e.g., `"io.kanata.kanata.dev"`).
    ///   - userID: UID of the target user. Typically the value of `getuid()`.
    /// - Returns: Parsed status. Returns `nil` if launchctl exits non-zero (e.g., job not registered).
    public static func query(label: String, userID: uid_t) -> LaunchdJobStatus? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = ["print", "gui/\(userID)/\(label)"]

        // Use Pipe to capture stdout
        let pipe = Pipe()
        proc.standardOutput = pipe
        // Discard stderr (suppresses "Bad request." messages when the job is not registered)
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return nil
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        // Non-zero exit = job not registered or similar -> return nil
        guard proc.terminationStatus == 0 else {
            return nil
        }

        let output = String(data: data, encoding: .utf8) ?? ""
        return parse(output)
    }
}
