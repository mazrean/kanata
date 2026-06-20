// Tests/ClusterManagerTests/GwImagePathResolverTests.swift

import Testing
import Foundation
@testable import ClusterManager

@Suite("GwImagePathResolver")
struct GwImagePathResolverTests {

    /// ディレクトリのみを実在扱いする FileManager モック。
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

    @Test("explicit 指定が実在すれば baseDir 基準で絶対化して返す")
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

    @Test("explicit が絶対パスならそのまま検証して返す")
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

    @Test("explicit が存在しなければ notFound を throw する")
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

    @Test("自動検出で brew レイアウトが優先される")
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

    @Test("brew が無ければ dev レイアウトへフォールバックする")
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

    @Test("どちらにも無ければ notFound に両候補を含む")
    func autoMissingThrowsSearched() throws {
        let fm = MockFileManager()
        do {
            _ = try GwImagePathResolver.resolve(
                explicit: "",
                kanataBinaryPath: Self.kanataBin,
                baseDir: "/base",
                fileManager: fm
            )
            Issue.record("notFound が throw されるべき")
        } catch GwImagePathError.notFound(let searched) {
            #expect(searched.contains("/opt/kanata/share/kanata/gw-image"))
            #expect(searched.contains("/base/.artifacts/gw-image"))
        }
    }
}
