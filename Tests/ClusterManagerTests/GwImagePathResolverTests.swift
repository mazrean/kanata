// Tests/ClusterManagerTests/GwImagePathResolverTests.swift

import Foundation
import Testing

@testable import ClusterManager

@Suite("GwImagePathResolver")
struct GwImagePathResolverTests {

    /// FileManager mock that treats only registered directories as existing.
    private final class MockFileManager: FileManager {
        var directories: Set<String> = []

        override func fileExists(atPath path: String, isDirectory: UnsafeMutablePointer<ObjCBool>?) -> Bool {
            if directories.contains(path) {
                isDirectory?.pointee = true
                return true
            }
            return false
        }
    }

    private static let kanataBin = "/opt/kanata/bin/kanata"

    @Test("explicit path is absolutized relative to baseDir and returned when it exists")
    func explicitResolved() throws {
        let fm = MockFileManager()
        fm.directories = ["/base/custom/gw"]

        let dir = try GwImagePathResolver.resolve(
            explicit: "custom/gw",
            kanataBinaryPath: Self.kanataBin,
            baseDir: "/base",
            fileManager: fm
        )
        #expect(dir == "/base/custom/gw")
    }

    @Test("absolute explicit path is validated and returned as-is")
    func explicitAbsolute() throws {
        let fm = MockFileManager()
        fm.directories = ["/abs/gw-image"]

        let dir = try GwImagePathResolver.resolve(
            explicit: "/abs/gw-image",
            kanataBinaryPath: Self.kanataBin,
            baseDir: "/base",
            fileManager: fm
        )
        #expect(dir == "/abs/gw-image")
    }

    @Test("throws notFound when explicit path does not exist")
    func explicitMissingThrows() throws {
        let fm = MockFileManager()
        #expect(throws: GwImagePathError.self) {
            try GwImagePathResolver.resolve(
                explicit: "/abs/missing",
                kanataBinaryPath: Self.kanataBin,
                baseDir: "/base",
                fileManager: fm
            )
        }
    }

    @Test("brew layout takes priority during auto-detection")
    func autoBrewWins() throws {
        let fm = MockFileManager()
        fm.directories = [
            "/opt/kanata/share/kanata/gw-image",
            "/base/.artifacts/gw-image",
        ]

        let dir = try GwImagePathResolver.resolve(
            explicit: "",
            kanataBinaryPath: Self.kanataBin,
            baseDir: "/base",
            fileManager: fm
        )
        #expect(dir == "/opt/kanata/share/kanata/gw-image")
    }

    @Test("falls back to dev layout when brew is not present")
    func autoDevFallback() throws {
        let fm = MockFileManager()
        fm.directories = ["/base/.artifacts/gw-image"]

        let dir = try GwImagePathResolver.resolve(
            explicit: "",
            kanataBinaryPath: Self.kanataBin,
            baseDir: "/base",
            fileManager: fm
        )
        #expect(dir == "/base/.artifacts/gw-image")
    }

    @Test("notFound contains both candidates when neither is present")
    func autoMissingThrowsSearched() throws {
        let fm = MockFileManager()
        do {
            _ = try GwImagePathResolver.resolve(
                explicit: "",
                kanataBinaryPath: Self.kanataBin,
                baseDir: "/base",
                fileManager: fm
            )
            Issue.record("notFound should have been thrown")
        } catch GwImagePathError.notFound(let searched) {
            #expect(searched.contains("/opt/kanata/share/kanata/gw-image"))
            #expect(searched.contains("/base/.artifacts/gw-image"))
        }
    }
}
