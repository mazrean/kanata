// Tests/ClusterManagerTests/ExecutableResolverTests.swift

import Foundation
import Testing

@testable import ClusterManager

@Suite("ExecutableResolver")
struct ExecutableResolverTests {

    // MARK: - resolveKanata: Absolute path cases

    @Test("resolveKanata: returns the path as-is when the absolute path exists")
    func resolveKanataAbsoluteExists() throws {
        let result = try ExecutableResolver.resolveKanata(
            argv0: "/usr/local/bin/kanata",
            path: nil,
            currentDirectory: "/tmp",
            fileExists: { $0 == "/usr/local/bin/kanata" }
        )
        #expect(result == "/usr/local/bin/kanata")
    }

    @Test("resolveKanata: falls back to PATH search when absolute path does not exist")
    func resolveKanataAbsoluteNotExists() throws {
        // argv0 is an absolute path but does not exist → should be found via PATH search
        let result = try ExecutableResolver.resolveKanata(
            argv0: "/nonexistent/kanata",
            path: "/usr/local/bin:/usr/bin",
            currentDirectory: "/tmp",
            fileExists: { $0 == "/usr/local/bin/kanata" }
        )
        #expect(result == "/usr/local/bin/kanata")
    }

    // MARK: - resolveKanata: Relative path cases

    @Test("resolveKanata: relative path is absolutized relative to currentDirectory")
    func resolveKanataRelative() throws {
        let result = try ExecutableResolver.resolveKanata(
            argv0: "./bin/kanata",
            path: nil,
            currentDirectory: "/home/user",
            fileExists: { $0 == "/home/user/bin/kanata" }
        )
        #expect(result == "/home/user/bin/kanata")
    }

    @Test("resolveKanata: falls back to PATH search when relative path does not exist")
    func resolveKanataRelativeNotExists() throws {
        let result = try ExecutableResolver.resolveKanata(
            argv0: "./missing/kanata",
            path: "/opt/homebrew/bin",
            currentDirectory: "/home/user",
            fileExists: { $0 == "/opt/homebrew/bin/kanata" }
        )
        #expect(result == "/opt/homebrew/bin/kanata")
    }

    // MARK: - resolveKanata: PATH search cases

    @Test("resolveKanata: searches PATH from the beginning when only a name is given")
    func resolveKanataNameOnly() throws {
        // found in the first directory of PATH
        let result = try ExecutableResolver.resolveKanata(
            argv0: "kanata",
            path: "/usr/local/bin:/usr/bin",
            currentDirectory: "/tmp",
            fileExists: { $0 == "/usr/local/bin/kanata" }
        )
        #expect(result == "/usr/local/bin/kanata")
    }

    @Test("resolveKanata: found in a subsequent PATH directory")
    func resolveKanataNameOnlySecondDir() throws {
        let result = try ExecutableResolver.resolveKanata(
            argv0: "kanata",
            path: "/usr/local/bin:/usr/bin",
            currentDirectory: "/tmp",
            fileExists: { $0 == "/usr/bin/kanata" }
        )
        #expect(result == "/usr/bin/kanata")
    }

    // MARK: - resolveKanata: Not found error cases

    @Test("resolveKanata: throws notFound when not found anywhere")
    func resolveKanataNotFound() throws {
        #expect(throws: ExecutableResolverError.self) {
            try ExecutableResolver.resolveKanata(
                argv0: "kanata",
                path: "/usr/local/bin:/usr/bin",
                currentDirectory: "/tmp",
                fileExists: { _ in false }
            )
        }
    }

    @Test("resolveKanata: notFound when PATH is nil and absolute path does not exist")
    func resolveKanataNoPath() throws {
        #expect(throws: ExecutableResolverError.self) {
            try ExecutableResolver.resolveKanata(
                argv0: "/nonexistent/kanata",
                path: nil,
                currentDirectory: "/tmp",
                fileExists: { _ in false }
            )
        }
    }

}
