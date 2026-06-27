// Sources/ClusterManager/GwImagePathResolver.swift
//
// Resolves the absolute path of the gw-image OCI Layout directory.
// Supports both brew and dev layouts.
// When an explicit path is provided, validates it instead of auto-detecting.
// Same pattern as ProbePathResolver (resolving read-only bundled assets).

import Foundation

// MARK: - Error definitions

/// Errors raised by GwImagePathResolver.
public enum GwImagePathError: Error, CustomStringConvertible {

    /// The gw-image OCI Layout directory was not found at any of the searched paths.
    case notFound(searched: [String])

    public var description: String {
        switch self {
        case .notFound(let searched):
            let list = searched.map { "  - \($0)" }.joined(separator: "\n")
            return """
                gw-image OCI Layout directory not found. Searched the following paths:
                \(list)
                Verify that the brew installation is correct or that .artifacts/gw-image exists.
                """
        }
    }
}

// MARK: - GwImagePathResolver

/// Utility that resolves and validates the absolute path of the gw-image OCI Layout directory.
///
/// Because the gateway can pull from a registry even when gw-image is not found,
/// callers may swallow the throw and pass an empty string (fail-fast is optional).
public enum GwImagePathResolver {

    /// Resolves, validates, and returns the absolute path of the gw-image OCI Layout directory.
    ///
    /// - When explicit is non-empty: resolves it relative to baseDir, validates directory existence, and returns it.
    /// - When explicit is empty: checks for the directory in the following order and returns the first found path.
    ///   1. `<parent of kanataBinaryPath>/../share/kanata/gw-image` (brew layout)
    ///   2. `<baseDir>/.artifacts/gw-image` (dev layout, Makefile output location)
    ///   Throws `GwImagePathError.notFound(searched:)` if neither is found.
    ///
    /// - Parameters:
    ///   - explicit: Explicitly specified gw-image directory path. Auto-detects if empty string.
    ///   - kanataBinaryPath: Absolute path to the kanata binary. Used for brew layout detection.
    ///   - baseDir: Base directory for relative path resolution (typically the cwd at cluster startup).
    ///   - fileManager: FileManager used for directory existence checks. Injectable for tests.
    /// - Returns: Absolute path of the gw-image OCI Layout directory.
    /// - Throws: `GwImagePathError.notFound` — when the directory is not found at any path.
    public static func resolve(
        explicit: String,
        kanataBinaryPath: String,
        baseDir: String,
        fileManager: FileManager = .default
    ) throws -> String {
        if !explicit.isEmpty {
            let dir = absolute(path: explicit, baseDir: baseDir)
            guard isDirectory(dir, fileManager) else {
                throw GwImagePathError.notFound(searched: [dir])
            }
            return dir
        }

        var searched: [String] = []

        // 1. brew layout: <binDir>/../share/kanata/gw-image
        let binDir = (kanataBinaryPath as NSString).deletingLastPathComponent
        let brewDir = URL(fileURLWithPath: "\(binDir)/../share/kanata/gw-image")
            .standardized.path
        searched.append(brewDir)
        if isDirectory(brewDir, fileManager) {
            return brewDir
        }

        // 2. dev layout: <baseDir>/.artifacts/gw-image
        let devDir = "\(baseDir)/.artifacts/gw-image"
        searched.append(devDir)
        if isDirectory(devDir, fileManager) {
            return devDir
        }

        throw GwImagePathError.notFound(searched: searched)
    }

    // MARK: - Private helpers

    private static func isDirectory(_ path: String, _ fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// Returns path unchanged if it starts with "/"; otherwise prepends baseDir + "/".
    private static func absolute(path: String, baseDir: String) -> String {
        guard !path.hasPrefix("/") else { return path }
        return "\(baseDir)/\(path)"
    }
}
