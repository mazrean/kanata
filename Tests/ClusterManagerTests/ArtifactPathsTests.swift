// Tests/ClusterManagerTests/ArtifactPathsTests.swift

import Testing
import Foundation
@testable import ClusterManager

@Suite("ArtifactPaths")
struct ArtifactPathsTests {

    // MARK: - ヘルパー

    /// テスト用の仮想ファイルシステムを持つ FileManager モック。
    /// 実ファイルを作らずにテストする。
    private final class MockFileManager: FileManager {
        /// isReadableFile が true を返すパスの集合
        var readableFiles: Set<String> = []
        /// fileExists(isDirectory:) が (true, true) を返すパスの集合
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

    /// brew レイアウト検出に使う架空の kanata バイナリパス。
    /// `<binDir>/../share/kanata/...` = `/opt/kanata/share/kanata/...` に解決される。
    private static let kanataBin = "/opt/kanata/bin/kanata"

    // MARK: - 相対パス → 絶対化

    @Test("相対パスは baseDir を基準に絶対化される")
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

    // MARK: - 絶対パスのパススルー

    @Test("既に絶対パスなら baseDir を付けない")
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

    @Test("相対パスと絶対パスが混在しても正しく処理される")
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

    // MARK: - brew レイアウトフォールバック

    @Test("kernel/nat-kernel が cwd で見つからなければ brew レイアウトへフォールバックする")
    func relativeKernelFallsBackToBrewLayout() throws {
        let fm = MockFileManager()
        // cwd (/base) には存在しない。brew レイアウトのみに存在する。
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

    @Test("cwd と brew の両方にあれば cwd (dev) が優先される")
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

    // MARK: - 欠損エラー

    @Test("kernelPath が存在しない場合は throw する")
    func missingKernelThrows() throws {
        let fm = MockFileManager()
        // kernelPath を登録しない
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

    @Test("natKernelPath が存在しない場合は throw する")
    func missingNatKernelThrows() throws {
        let fm = MockFileManager()
        fm.readableFiles = ["/base/kernel"]
        // natKernelPath を登録しない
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

    @Test("artifactsDir が存在しない場合は notFound を throw する")
    func missingArtifactsDirThrows() throws {
        let fm = MockFileManager()
        fm.readableFiles = ["/base/kernel", "/base/nat-kernel"]
        // artifactsDir を登録しない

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

    @Test("artifactsDir がファイルの場合は notFound を throw する")
    func artifactsDirIsFileThrows() throws {
        let fm = MockFileManager()
        // artifactsDir をファイルとして登録(ディレクトリではない)
        fm.readableFiles = ["/base/kernel", "/base/nat-kernel", "/base/artifacts"]
        // directories には登録しない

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

    @Test("絶対指定の欠損は notFound(path:) を返す")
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
            Issue.record("notFound が throw されるべき")
        } catch ArtifactPathError.notFound(let path) {
            #expect(path == "/missing/kernel")
        }
    }

    @Test("相対指定の欠損は notFoundSearched に dev/brew 両候補を含む")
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
            Issue.record("notFoundSearched が throw されるべき")
        } catch ArtifactPathError.notFoundSearched(let searched) {
            #expect(searched.contains("/base/.artifacts/kernel/vmlinux"))
            #expect(searched.contains("/opt/kanata/share/kanata/kernel/vmlinux"))
        }
    }
}
