// Sources/ClusterManager/ProbePathResolver.swift
//
// Resolves the absolute path of the host-side directory containing the kanata-probe binary.
// Supports both brew and dev layouts.
// When an explicit path is provided, validates it instead of auto-detecting.

import Foundation

// MARK: - Error definitions

/// Errors raised by ProbePathResolver.
public enum ProbePathError: Error, CustomStringConvertible {

    /// The kanata-probe binary was not found at any of the searched paths.
    case notFound(searched: [String])

    public var description: String {
        switch self {
        case .notFound(let searched):
            let list = searched.map { "  - \($0)" }.joined(separator: "\n")
            return """
                kanata-probe binary not found. Searched the following paths:
                \(list)
                Verify that the brew installation is correct or that .build/kanata-probe exists.
                """
        }
    }
}

// MARK: - ProbePathResolver

/// Utility that resolves and validates the absolute path of the host-side directory
/// containing the kanata-probe binary.
///
/// Designed as a pure function; FileManager is injectable to facilitate unit testing.
public enum ProbePathResolver {

    /// Resolves, validates, and returns the absolute path of the host-side directory
    /// containing the kanata-probe binary.
    ///
    /// - When explicit is non-empty: resolves it relative to baseDir, verifies that
    ///   kanata-probe exists inside it, and returns the directory's absolute path.
    /// - When explicit is empty: checks for kanata-probe in the following order and
    ///   returns the absolute path of the first directory found.
    ///   1. `<parent of kanataBinaryPath>/../share/kanata/probe` (brew layout)
    ///   2. `baseDir/.build/kanata-probe` (dev layout, Makefile output location)
    ///   Throws `ProbePathError.notFound(searched:)` if neither is found.
    ///
    /// - Parameters:
    ///   - explicit: Explicitly specified probe directory path. Auto-detects if empty string.
    ///   - kanataBinaryPath: Absolute path to the kanata binary. Used for brew layout detection.
    ///   - baseDir: Base directory for relative path resolution (typically the cwd at cluster startup).
    ///   - fileManager: FileManager used for file existence checks. Injectable for tests.
    /// - Returns: Absolute path of the directory containing the kanata-probe binary.
    /// - Throws: `ProbePathError.notFound` — when the binary is not found at any path.
    public static func resolve(
        explicit: String,
        kanataBinaryPath: String,
        baseDir: String,
        fileManager: FileManager = .default
    ) throws -> String {
        if !explicit.isEmpty {
            // Explicit path: resolve relative to baseDir and verify kanata-probe exists
            let dir = absolute(path: explicit, baseDir: baseDir)
            let probe = (dir as NSString).appendingPathComponent("kanata-probe")
            guard fileManager.fileExists(atPath: probe) else {
                throw ProbePathError.notFound(searched: [probe])
            }
            return dir
        }

        // Auto-detect: search in order of brew layout -> dev layout
        var searched: [String] = []

        // 1. brew layout: <binDir>/../share/kanata/probe/kanata-probe
        let binDir = (kanataBinaryPath as NSString).deletingLastPathComponent
        let brewDir = URL(fileURLWithPath: "\(binDir)/../share/kanata/probe")
            .standardized.path
        let brewProbe = (brewDir as NSString).appendingPathComponent("kanata-probe")
        searched.append(brewProbe)
        if fileManager.fileExists(atPath: brewProbe) {
            return brewDir
        }

        // 2. dev layout: baseDir/.build/kanata-probe/kanata-probe
        let devDir = "\(baseDir)/.build/kanata-probe"
        let devProbe = (devDir as NSString).appendingPathComponent("kanata-probe")
        searched.append(devProbe)
        if fileManager.fileExists(atPath: devProbe) {
            return devDir
        }

        // Nothing found
        throw ProbePathError.notFound(searched: searched)
    }

    // MARK: - Private

    /// Returns path unchanged if it starts with "/"; otherwise prepends baseDir + "/".
    private static func absolute(path: String, baseDir: String) -> String {
        guard !path.hasPrefix("/") else { return path }
        return "\(baseDir)/\(path)"
    }
}
