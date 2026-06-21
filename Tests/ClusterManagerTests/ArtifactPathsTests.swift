// Tests/ClusterManagerTests/ArtifactPathsTests.swift

import Testing
import Foundation
@testable import ClusterManager

@Suite("ArtifactPaths")
struct ArtifactPathsTests {

    // MARK: - Helpers

    /// FileManager mock with a virtual filesystem for testing.
    /// Tests run without creating real files.
    private final class MockFileManager: FileManager {
        /// paths for which isReadableFile returns true
        var readableFiles: Set<String> = []
        /// paths for which fileExists(isDirectory:) returns (true, true)
        var directories: Set<String> = []

        override func isReadableFile(atPath path: String) -> Bool {
            readableFiles.contains(path)
        }

        override func fileExists(atPath path: String, isDirectory: UnsafeMutablePointer<ObjCBool>?) -> Bool {
            if directories.contains(path) {
                isDirectory?.pointee = true
                return true
            }
            if readableFiles.contains(path) {
                isDirectory?.pointee = false
                return true
            }
            return false
        }
    }

    /// Imaginary kanata binary path used for brew layout detection.
    /// Resolves `<binDir>/../share/kanata/...` = `/opt/kanata/share/kanata/...`.
    private static let kanataBin = "/opt/kanata/bin/kanata"

    // MARK: - Relative paths → absolutization

    @Test("relative paths are absolutized relative to baseDir")
    func relativePathsAreAbsolutized() throws {
        let fm = MockFileManager()
        fm.readableFiles = ["/base/kernel", "/base/nat-kernel"]
        fm.directories   = ["/base/artifacts"]

        let result = try ArtifactPaths.resolve(
            kernelPath:    "kernel",
            natKernelPath: "nat-kernel",
            artifactsDir:  "artifacts",
            baseDir:       "/base",
            kanataBinaryPath: Self.kanataBin,
            fileManager:   fm
        )

        #expect(result.kernelPath    == "/base/kernel")
        #expect(result.natKernelPath == "/base/nat-kernel")
        #expect(result.artifactsDir  == "/base/artifacts")
    }

    // MARK: - Absolute path pass-through

    @Test("already-absolute paths are not prefixed with baseDir")
    func absolutePathsPassThrough() throws {
        let fm = MockFileManager()
        fm.readableFiles = ["/abs/kernel", "/abs/nat-kernel"]
        fm.directories   = ["/abs/artifacts"]

        let result = try ArtifactPaths.resolve(
            kernelPath:    "/abs/kernel",
            natKernelPath: "/abs/nat-kernel",
            artifactsDir:  "/abs/artifacts",
            baseDir:       "/base",
            kanataBinaryPath: Self.kanataBin,
            fileManager:   fm
        )

        #expect(result.kernelPath    == "/abs/kernel")
        #expect(result.natKernelPath == "/abs/nat-kernel")
        #expect(result.artifactsDir  == "/abs/artifacts")
    }

    @Test("mixed relative and absolute paths are each handled correctly")
    func mixedPaths() throws {
        let fm = MockFileManager()
        fm.readableFiles = ["/base/kernel", "/abs/nat-kernel"]
        fm.directories   = ["/base/artifacts"]

        let result = try ArtifactPaths.resolve(
            kernelPath:    "kernel",
            natKernelPath: "/abs/nat-kernel",
            artifactsDir:  "artifacts",
            baseDir:       "/base",
            kanataBinaryPath: Self.kanataBin,
            fileManager:   fm
        )

        #expect(result.kernelPath    == "/base/kernel")
        #expect(result.natKernelPath == "/abs/nat-kernel")
        #expect(result.artifactsDir  == "/base/artifacts")
    }

    // MARK: - Brew layout fallback

    @Test("falls back to brew layout when kernel/nat-kernel are not found in cwd")
    func relativeKernelFallsBackToBrewLayout() throws {
        let fm = MockFileManager()
        // not present in cwd (/base); only present under the brew layout
        fm.readableFiles = [
            "/opt/kanata/share/kanata/kernel/vmlinux",
            "/opt/kanata/share/kanata/nat-kernel/vmlinux",
        ]
        fm.directories = ["/base/artifacts"]

        let result = try ArtifactPaths.resolve(
            kernelPath:    ".artifacts/kernel/vmlinux",
            natKernelPath: ".artifacts/nat-kernel/vmlinux",
            artifactsDir:  "artifacts",
            baseDir:       "/base",
            kanataBinaryPath: Self.kanataBin,
            fileManager:   fm
        )

        #expect(result.kernelPath    == "/opt/kanata/share/kanata/kernel/vmlinux")
        #expect(result.natKernelPath == "/opt/kanata/share/kanata/nat-kernel/vmlinux")
    }

    @Test("cwd (dev) takes priority when present in both cwd and brew")
    func devLayoutWinsOverBrew() throws {
        let fm = MockFileManager()
        fm.readableFiles = [
            "/base/.artifacts/kernel/vmlinux",
            "/base/.artifacts/nat-kernel/vmlinux",
            "/opt/kanata/share/kanata/kernel/vmlinux",
            "/opt/kanata/share/kanata/nat-kernel/vmlinux",
        ]
        fm.directories = ["/base/artifacts"]

        let result = try ArtifactPaths.resolve(
            kernelPath:    ".artifacts/kernel/vmlinux",
            natKernelPath: ".artifacts/nat-kernel/vmlinux",
            artifactsDir:  "artifacts",
            baseDir:       "/base",
            kanataBinaryPath: Self.kanataBin,
            fileManager:   fm
        )

        #expect(result.kernelPath    == "/base/.artifacts/kernel/vmlinux")
        #expect(result.natKernelPath == "/base/.artifacts/nat-kernel/vmlinux")
    }

    // MARK: - Missing path errors

    @Test("throws when kernelPath does not exist")
    func missingKernelThrows() throws {
        let fm = MockFileManager()
        // do not register kernelPath
        fm.readableFiles = ["/base/nat-kernel"]
        fm.directories   = ["/base/artifacts"]

        #expect(throws: ArtifactPathError.self) {
            try ArtifactPaths.resolve(
                kernelPath:    "kernel",
                natKernelPath: "nat-kernel",
                artifactsDir:  "artifacts",
                baseDir:       "/base",
                kanataBinaryPath: Self.kanataBin,
                fileManager:   fm
            )
        }
    }

    @Test("throws when natKernelPath does not exist")
    func missingNatKernelThrows() throws {
        let fm = MockFileManager()
        fm.readableFiles = ["/base/kernel"]
        // do not register natKernelPath
        fm.directories   = ["/base/artifacts"]

        #expect(throws: ArtifactPathError.self) {
            try ArtifactPaths.resolve(
                kernelPath:    "kernel",
                natKernelPath: "nat-kernel",
                artifactsDir:  "artifacts",
                baseDir:       "/base",
                kanataBinaryPath: Self.kanataBin,
                fileManager:   fm
            )
        }
    }

    @Test("throws notFound when artifactsDir does not exist")
    func missingArtifactsDirThrows() throws {
        let fm = MockFileManager()
        fm.readableFiles = ["/base/kernel", "/base/nat-kernel"]
        // do not register artifactsDir

        #expect(throws: ArtifactPathError.self) {
            try ArtifactPaths.resolve(
                kernelPath:    "kernel",
                natKernelPath: "nat-kernel",
                artifactsDir:  "artifacts",
                baseDir:       "/base",
                kanataBinaryPath: Self.kanataBin,
                fileManager:   fm
            )
        }
    }

    @Test("throws notFound when artifactsDir is a file")
    func artifactsDirIsFileThrows() throws {
        let fm = MockFileManager()
        // register artifactsDir as a file (not a directory)
        fm.readableFiles = ["/base/kernel", "/base/nat-kernel", "/base/artifacts"]
        // do not register in directories

        #expect(throws: ArtifactPathError.self) {
            try ArtifactPaths.resolve(
                kernelPath:    "kernel",
                natKernelPath: "nat-kernel",
                artifactsDir:  "artifacts",
                baseDir:       "/base",
                kanataBinaryPath: Self.kanataBin,
                fileManager:   fm
            )
        }
    }

    @Test("missing absolute path throws notFound(path:)")
    func absoluteMissingThrowsNotFoundPath() throws {
        let fm = MockFileManager()
        fm.readableFiles = []
        fm.directories   = []

        do {
            _ = try ArtifactPaths.resolve(
                kernelPath:    "/missing/kernel",
                natKernelPath: "/missing/nat-kernel",
                artifactsDir:  "/missing/artifacts",
                baseDir:       "/base",
                kanataBinaryPath: Self.kanataBin,
                fileManager:   fm
            )
            Issue.record("notFound should have been thrown")
        } catch ArtifactPathError.notFound(let path) {
            #expect(path == "/missing/kernel")
        }
    }

    @Test("missing relative path throws notFoundSearched containing both dev/brew candidates")
    func relativeMissingThrowsNotFoundSearched() throws {
        let fm = MockFileManager()
        fm.readableFiles = []
        fm.directories   = []

        do {
            _ = try ArtifactPaths.resolve(
                kernelPath:    ".artifacts/kernel/vmlinux",
                natKernelPath: ".artifacts/nat-kernel/vmlinux",
                artifactsDir:  "artifacts",
                baseDir:       "/base",
                kanataBinaryPath: Self.kanataBin,
                fileManager:   fm
            )
            Issue.record("notFoundSearched should have been thrown")
        } catch ArtifactPathError.notFoundSearched(let searched) {
            #expect(searched.contains("/base/.artifacts/kernel/vmlinux"))
            #expect(searched.contains("/opt/kanata/share/kanata/kernel/vmlinux"))
        }
    }
}
