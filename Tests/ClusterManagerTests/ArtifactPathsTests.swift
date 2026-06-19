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
            fileManager:   fm
        )

        #expect(result.kernelPath    == "/base/kernel")
        #expect(result.natKernelPath == "/abs/nat-kernel")
        #expect(result.artifactsDir  == "/base/artifacts")
    }

    // MARK: - 欠損エラー

    @Test("kernelPath が存在しない場合は notFound を throw する")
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
                fileManager:   fm
            )
        }
    }

    @Test("natKernelPath が存在しない場合は notFound を throw する")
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
                fileManager:   fm
            )
        }
    }

    @Test("notFound エラーは欠損パスを含むメッセージを返す")
    func notFoundDescriptionContainsPath() throws {
        let fm = MockFileManager()
        fm.readableFiles = []
        fm.directories   = []

        do {
            try ArtifactPaths.resolve(
                kernelPath:    "/missing/kernel",
                natKernelPath: "/missing/nat-kernel",
                artifactsDir:  "/missing/artifacts",
                baseDir:       "/base",
                fileManager:   fm
            )
            Issue.record("notFound が throw されるべき")
        } catch ArtifactPathError.notFound(let path) {
            #expect(path == "/missing/kernel")
        }
    }
}
