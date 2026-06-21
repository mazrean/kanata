// Tests/ClusterManagerTests/ProbePathResolverTests.swift

import Testing
import Foundation
@testable import ClusterManager

@Suite("ProbePathResolver")
struct ProbePathResolverTests {

    // MARK: - Helpers

    /// Helper that creates a kanata-probe file inside a temporary directory for testing.
    private func makeTempDir() throws -> (url: URL, cleanup: () -> Void) {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProbePathResolverTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        return (tmp, { try? FileManager.default.removeItem(at: tmp) })
    }

    // MARK: - explicit path

    @Test("non-empty explicit: absolutized relative to baseDir; returns directory when kanata-probe exists")
    func explicitRelativePathReturnsDir() throws {
        let (tmp, cleanup) = try makeTempDir()
        defer { cleanup() }

        // create tmp/myprobe/kanata-probe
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

    @Test("absolute explicit path: ignores baseDir and returns the absolute directory")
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

    @Test("non-empty explicit throws notFound when kanata-probe is absent")
    func explicitMissingProbeThrows() throws {
        let (tmp, cleanup) = try makeTempDir()
        defer { cleanup() }

        // directory exists but kanata-probe file is absent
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

    // MARK: - Brew layout detection

    @Test("empty explicit: returns brew layout share/kanata/probe when kanata-probe is present there")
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

        // compare against the real path since URL.standardized normalizes it
        let expected = URL(fileURLWithPath: "\(binDir.path)/../share/kanata/probe").standardized.path
        #expect(result == expected)
    }

    // MARK: - Dev layout fallback

    @Test("empty explicit: returns baseDir/.build/kanata-probe when kanata-probe is absent from brew path")
    func devLayoutFallback() throws {
        let (tmp, cleanup) = try makeTempDir()
        defer { cleanup() }

        // dev layout: tmp/.build/kanata-probe/kanata-probe
        let devProbeDir = tmp.appendingPathComponent(".build/kanata-probe")
        try FileManager.default.createDirectory(at: devProbeDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: devProbeDir.appendingPathComponent("kanata-probe").path, contents: nil)

        // place kanata binary outside the brew path (share/kanata/probe does not exist)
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

    // MARK: - Neither layout found

    @Test("empty explicit: throws notFound when neither brew nor dev layout exists")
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

    @Test("notFound error has a description containing the searched paths")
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
            Issue.record("notFound should have been thrown")
        } catch ProbePathError.notFound(let searched) {
            #expect(!searched.isEmpty)
            // both brew and dev paths are recorded
            #expect(searched.count == 2)
            // description contains the searched paths
            let desc = ProbePathError.notFound(searched: searched).description
            for path in searched {
                #expect(desc.contains(path))
            }
        }
    }
}
