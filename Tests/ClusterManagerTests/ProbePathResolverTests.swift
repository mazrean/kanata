// Tests/ClusterManagerTests/ProbePathResolverTests.swift

import Testing
import Foundation
@testable import ClusterManager

@Suite("ProbePathResolver")
struct ProbePathResolverTests {

    // MARK: - ヘルパー

    /// テスト用にテンポラリディレクトリ内に kanata-probe ファイルを作成するヘルパー。
    private func makeTempDir() throws -> (url: URL, cleanup: () -> Void) {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProbePathResolverTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        return (tmp, { try? FileManager.default.removeItem(at: tmp) })
    }

    // MARK: - explicit 指定

    @Test("explicit 非空: baseDir 基準で絶対化し kanata-probe が存在すればディレクトリを返す")
    func explicitRelativePathReturnsDir() throws {
        let (tmp, cleanup) = try makeTempDir()
        defer { cleanup() }

        // tmp/myprobe/kanata-probe を作成
        let probeDir = tmp.appendingPathComponent("myprobe")
        try FileManager.default.createDirectory(at: probeDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: probeDir.appendingPathComponent("kanata-probe").path, contents: nil)

        let result = try ProbePathResolver.resolve(
            explicit:          "myprobe",
            kanataBinaryPath:  "/usr/local/bin/kanata",
            baseDir:           tmp.path
        )

        #expect(result == probeDir.path)
    }

    @Test("explicit 絶対パス: baseDir を無視して絶対パスのディレクトリを返す")
    func explicitAbsolutePathReturnsDir() throws {
        let (tmp, cleanup) = try makeTempDir()
        defer { cleanup() }

        let probeDir = tmp.appendingPathComponent("absprobe")
        try FileManager.default.createDirectory(at: probeDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: probeDir.appendingPathComponent("kanata-probe").path, contents: nil)

        let result = try ProbePathResolver.resolve(
            explicit:          probeDir.path,
            kanataBinaryPath:  "/usr/local/bin/kanata",
            baseDir:           "/some/other/dir"
        )

        #expect(result == probeDir.path)
    }

    @Test("explicit 非空で kanata-probe が無い場合は notFound を throw する")
    func explicitMissingProbeThrows() throws {
        let (tmp, cleanup) = try makeTempDir()
        defer { cleanup() }

        // ディレクトリは存在するが kanata-probe ファイルがない
        let emptyDir = tmp.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)

        #expect(throws: ProbePathError.self) {
            try ProbePathResolver.resolve(
                explicit:          emptyDir.path,
                kanataBinaryPath:  "/usr/local/bin/kanata",
                baseDir:           tmp.path
            )
        }
    }

    // MARK: - brew レイアウト検出

    @Test("explicit 空: brew レイアウトの share/kanata/probe に kanata-probe があれば返す")
    func brewLayoutDetected() throws {
        let (tmp, cleanup) = try makeTempDir()
        defer { cleanup() }

        // brew layout: tmp/bin/kanata + tmp/share/kanata/probe/kanata-probe
        let binDir = tmp.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: binDir.appendingPathComponent("kanata").path, contents: nil)

        let brewProbeDir = tmp.appendingPathComponent("share/kanata/probe")
        try FileManager.default.createDirectory(at: brewProbeDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: brewProbeDir.appendingPathComponent("kanata-probe").path, contents: nil)

        let kanataBin = binDir.appendingPathComponent("kanata").path

        let result = try ProbePathResolver.resolve(
            explicit:         "",
            kanataBinaryPath: kanataBin,
            baseDir:          "/nonexistent/base"
        )

        // URL.standardized で正規化されるため実パスと比較
        let expected = URL(fileURLWithPath: "\(binDir.path)/../share/kanata/probe").standardized.path
        #expect(result == expected)
    }

    // MARK: - dev レイアウト fallback

    @Test("explicit 空: brew パスになく baseDir/.build/kanata-probe に kanata-probe があれば返す")
    func devLayoutFallback() throws {
        let (tmp, cleanup) = try makeTempDir()
        defer { cleanup() }

        // dev layout: tmp/.build/kanata-probe/kanata-probe
        let devProbeDir = tmp.appendingPathComponent(".build/kanata-probe")
        try FileManager.default.createDirectory(at: devProbeDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: devProbeDir.appendingPathComponent("kanata-probe").path, contents: nil)

        // brew パスを外れた場所に kanata バイナリを置く(share/kanata/probe は存在しない)
        let binDir = tmp.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let kanataBin = binDir.appendingPathComponent("kanata").path
        FileManager.default.createFile(atPath: kanataBin, contents: nil)

        let result = try ProbePathResolver.resolve(
            explicit:         "",
            kanataBinaryPath: kanataBin,
            baseDir:          tmp.path
        )

        #expect(result == devProbeDir.path)
    }

    // MARK: - 全滅

    @Test("explicit 空: brew も dev も存在しなければ notFound を throw する")
    func neitherLayoutThrows() throws {
        let (tmp, cleanup) = try makeTempDir()
        defer { cleanup() }

        let binDir = tmp.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let kanataBin = binDir.appendingPathComponent("kanata").path
        FileManager.default.createFile(atPath: kanataBin, contents: nil)

        #expect(throws: ProbePathError.self) {
            try ProbePathResolver.resolve(
                explicit:         "",
                kanataBinaryPath: kanataBin,
                baseDir:          tmp.path
            )
        }
    }

    @Test("notFound エラーは探索したパスを含む description を持つ")
    func notFoundDescriptionContainsSearchedPaths() throws {
        let (tmp, cleanup) = try makeTempDir()
        defer { cleanup() }

        let binDir = tmp.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let kanataBin = binDir.appendingPathComponent("kanata").path
        FileManager.default.createFile(atPath: kanataBin, contents: nil)

        do {
            try ProbePathResolver.resolve(
                explicit:         "",
                kanataBinaryPath: kanataBin,
                baseDir:          tmp.path
            )
            Issue.record("notFound が throw されるべき")
        } catch ProbePathError.notFound(let searched) {
            #expect(!searched.isEmpty)
            // brew パスと dev パスの両方が記録されている
            #expect(searched.count == 2)
            // description に探索パスが含まれている
            let desc = ProbePathError.notFound(searched: searched).description
            for path in searched {
                #expect(desc.contains(path))
            }
        }
    }
}
