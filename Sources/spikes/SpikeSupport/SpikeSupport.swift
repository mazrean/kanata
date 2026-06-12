import Foundation
import Logging

/// Shared utilities for spike executables.
/// All spike targets and their support code are deleted after evaluation (ADR-0007).
public enum SpikeSupport {
    /// Bootstrap a stderr logger for a spike.
    public static func logger(label: String) -> Logger {
        LoggingSystem.bootstrap(StreamLogHandler.standardError)
        return Logger(label: label)
    }

    /// Exit with a labelled result so spike output is easy to grep.
    public static func report(label: String, passed: Bool, detail: String = "") -> Never {
        let status = passed ? "PASS" : "FAIL"
        print("[\(status)] \(label)\(detail.isEmpty ? "" : ": \(detail)")")
        exit(passed ? 0 : 1)
    }
}
