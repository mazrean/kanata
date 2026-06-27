// Sources/ClusterManager/ArtifactPaths.swift
//
// Resolves kernel/artifact paths to absolute paths relative to the kanata startup cwd
// and validates that they exist.
// Note: these are relative to cwd, not to WorkingDirectory (the cluster state directory).

import Foundation

/// Value type holding resolved and validated kernel/artifact paths.
public struct ResolvedArtifactPaths: Sendable {
    /// Resolved absolute kernel image path
    public let kernelPath: String

    /// Resolved absolute NAT kernel image path
    public let natKernelPath: String

    /// Resolved absolute artifacts directory path
    public let artifactsDir: String
}

/// Error thrown when a kernel/artifact path cannot be found.
public enum ArtifactPathError: Error, CustomStringConvertible {
    case notFound(path: String)
    /// Relative path resolution searched multiple candidates (dev cwd / brew layout) but found nothing.
    case notFoundSearched(searched: [String])

    public var description: String {
        switch self {
        case .notFound(let path):
            return "artifact path not found: '\(path)' — check that the path exists and kanata is launched from the correct working directory"
        case .notFoundSearched(let searched):
            let list = searched.map { "  - \($0)" }.joined(separator: "\n")
            return """
                artifact path not found. Searched the following paths:
                \(list)
                Verify that the brew installation is correct or that .artifacts/... exists relative to the cwd.
                """
        }
    }
}

/// Utility that resolves kernel/artifact paths to absolute paths and validates their existence.
public enum ArtifactPaths {

    /// Resolves relative paths to absolute paths and validates their existence as files/directories.
    ///
    /// - Parameters:
    ///   - kernelPath: Kernel image path (relative or absolute).
    ///   - natKernelPath: NAT kernel image path (relative or absolute).
    ///   - artifactsDir: Artifacts directory path (relative or absolute). This is a writable cache,
    ///     so it is not resolved to the read-only brew prefix (caller must supply a writable path).
    ///   - baseDir: Base directory for relative paths. Typically `FileManager.default.currentDirectoryPath`.
    ///   - kanataBinaryPath: Absolute path to the kanata binary. Used for brew layout
    ///     (`<binDir>/../share/kanata/...`) fallback detection of kernel/nat-kernel.
    ///   - fileManager: FileManager used for existence validation. Injectable for tests.
    /// - Returns: Resolved and validated `ResolvedArtifactPaths`.
    /// - Throws: `ArtifactPathError.notFound(path:)` or `.notFoundSearched(searched:)` if a path does not exist.
    public static func resolve(
        kernelPath: String,
        natKernelPath: String,
        artifactsDir: String,
        baseDir: String,
        kanataBinaryPath: String,
        fileManager: FileManager = .default
    ) throws -> ResolvedArtifactPaths {
        // kernel / nat-kernel are read-only bundled assets: resolve in order of dev (cwd-relative) -> brew layout.
        let absKernel = try resolveBundledFile(
            path: kernelPath, brewSubpath: "kernel/vmlinux",
            baseDir: baseDir, kanataBinaryPath: kanataBinaryPath, fileManager: fileManager
        )
        let absNatKernel = try resolveBundledFile(
            path: natKernelPath, brewSubpath: "nat-kernel/vmlinux",
            baseDir: baseDir, kanataBinaryPath: kanataBinaryPath, fileManager: fileManager
        )

        // artifacts-dir is a writable cache; do not resolve to brew prefix — resolve relative to cwd and validate as a directory.
        let absArtifacts = absolute(path: artifactsDir, baseDir: baseDir)
        var isDir: ObjCBool = false
        let exists = fileManager.fileExists(atPath: absArtifacts, isDirectory: &isDir)
        guard exists && isDir.boolValue else {
            throw ArtifactPathError.notFound(path: absArtifacts)
        }

        return ResolvedArtifactPaths(
            kernelPath: absKernel,
            natKernelPath: absNatKernel,
            artifactsDir: absArtifacts
        )
    }

    // MARK: - Private

    /// Resolves a read-only bundled file (kernel/nat-kernel).
    /// - Absolute path: validates and returns as-is.
    /// - Relative path: tries in order: 1. `<baseDir>/<path>` (dev cwd) -> 2. `<binDir>/../share/kanata/<brewSubpath>` (brew).
    private static func resolveBundledFile(
        path: String,
        brewSubpath: String,
        baseDir: String,
        kanataBinaryPath: String,
        fileManager: FileManager
    ) throws -> String {
        if path.hasPrefix("/") {
            guard fileManager.isReadableFile(atPath: path) else {
                throw ArtifactPathError.notFound(path: path)
            }
            return path
        }

        var searched: [String] = []

        // 1. dev layout: relative to baseDir
        let devPath = "\(baseDir)/\(path)"
        searched.append(devPath)
        if fileManager.isReadableFile(atPath: devPath) { return devPath }

        // 2. brew layout: <binDir>/../share/kanata/<brewSubpath>
        let binDir = (kanataBinaryPath as NSString).deletingLastPathComponent
        let brewPath = URL(fileURLWithPath: "\(binDir)/../share/kanata/\(brewSubpath)")
            .standardized.path
        searched.append(brewPath)
        if fileManager.isReadableFile(atPath: brewPath) { return brewPath }

        throw ArtifactPathError.notFoundSearched(searched: searched)
    }

    /// Returns path unchanged if it starts with "/"; otherwise prepends baseDir + "/".
    private static func absolute(path: String, baseDir: String) -> String {
        guard !path.hasPrefix("/") else { return path }
        return "\(baseDir)/\(path)"
    }
}
