// Sources/ClusterManager/ExecutableResolver.swift
//
// Robustly resolves the absolute path of the kanata executable binary.

import Foundation

// MARK: - Error definitions

/// Errors raised by ExecutableResolver.
public enum ExecutableResolverError: Error, CustomStringConvertible {

    /// The kanata binary was not found via argv0 or PATH.
    case notFound(argv0: String)

    public var description: String {
        switch self {
        case .notFound(let argv0):
            return """
                kanata binary not found (argv0="\(argv0)"). \
                Verify that kanata is included in PATH.
                """
        }
    }
}

// MARK: - ExecutableResolver

/// Utility that resolves the path of the kanata executable binary.
///
/// Designed as a pure function; inputs (argv0 / PATH / FileManager equivalent) are
/// injectable to facilitate unit testing.
public struct ExecutableResolver {

    // MARK: - kanata binary path resolution

    /// Resolves the absolute path of the kanata binary from argv0.
    ///
    /// Resolution algorithm:
    /// 1. argv0 is an absolute path **and** exists -> return as-is.
    /// 2. argv0 is an absolute path but does not exist -> fall through to step 3 (no passthrough; this matters).
    /// 3. argv0 is a relative path -> resolve relative to `currentDirectory` and verify existence.
    /// 4. Scan PATH from the beginning looking for "kanata".
    /// 5. If nothing found, throw `.notFound`.
    ///
    /// - Parameters:
    ///   - argv0: String equivalent to `CommandLine.arguments[0]`.
    ///   - path: PATH string used for searching. Defaults to `ProcessInfo.processInfo.environment["PATH"]`.
    ///   - currentDirectory: Directory used for relative path resolution. Defaults to `FileManager.default.currentDirectoryPath`.
    ///   - fileExists: Closure for file existence checks. Replace in tests.
    /// - Returns: Absolute path of the kanata binary confirmed to exist.
    /// - Throws: `ExecutableResolverError.notFound` — when the binary cannot be found.
    public static func resolveKanata(
        argv0: String,
        path: String? = ProcessInfo.processInfo.environment["PATH"],
        currentDirectory: String = FileManager.default.currentDirectoryPath,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) throws -> String {
        // 1. Absolute path and exists
        if argv0.hasPrefix("/") && fileExists(argv0) {
            return argv0
        }

        // 2. Relative path (contains "/" but not absolute) -> resolve relative to currentDirectory
        if argv0.contains("/") && !argv0.hasPrefix("/") {
            let raw = (currentDirectory as NSString).appendingPathComponent(argv0)
            // Normalize to remove "." and ".." components
            let resolved = URL(fileURLWithPath: raw).standardized.path
            if fileExists(resolved) {
                return resolved
            }
        }

        // 3. Scan PATH looking for "kanata"
        let binaryName = (argv0 as NSString).lastPathComponent
        let searchName = binaryName.isEmpty ? "kanata" : binaryName
        if let pathValue = path {
            for dir in pathValue.split(separator: ":", omittingEmptySubsequences: true) {
                let candidate = (String(dir) as NSString).appendingPathComponent(searchName)
                if fileExists(candidate) {
                    return candidate
                }
            }
        }

        // 4. Nothing found
        throw ExecutableResolverError.notFound(argv0: argv0)
    }
}
