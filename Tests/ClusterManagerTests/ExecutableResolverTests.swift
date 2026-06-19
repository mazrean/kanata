// Tests/ClusterManagerTests/ExecutableResolverTests.swift

import Testing
import Foundation
@testable import ClusterManager

@Suite("ExecutableResolver")
struct ExecutableResolverTests {

    // MARK: - resolveKanata: 絶対パス系

    @Test("resolveKanata: 絶対パスが実在する場合はそのまま返す")
    func resolveKanataAbsoluteExists() throws {
        let result = try ExecutableResolver.resolveKanata(
            argv0: "/usr/local/bin/kanata",
            path: nil,
            currentDirectory: "/tmp",
            fileExists: { $0 == "/usr/local/bin/kanata" }
        )
        #expect(result == "/usr/local/bin/kanata")
    }

    @Test("resolveKanata: 絶対パスだが実在しない場合は PATH 探索に落ちる")
    func resolveKanataAbsoluteNotExists() throws {
        // argv0 は絶対パスだが存在しない → PATH 探索で見つかるはず
        let result = try ExecutableResolver.resolveKanata(
            argv0: "/nonexistent/kanata",
            path: "/usr/local/bin:/usr/bin",
            currentDirectory: "/tmp",
            fileExists: { $0 == "/usr/local/bin/kanata" }
        )
        #expect(result == "/usr/local/bin/kanata")
    }

    // MARK: - resolveKanata: 相対パス系

    @Test("resolveKanata: 相対パスは currentDirectory 基準で絶対化する")
    func resolveKanataRelative() throws {
        let result = try ExecutableResolver.resolveKanata(
            argv0: "./bin/kanata",
            path: nil,
            currentDirectory: "/home/user",
            fileExists: { $0 == "/home/user/bin/kanata" }
        )
        #expect(result == "/home/user/bin/kanata")
    }

    @Test("resolveKanata: 相対パスが実在しない場合は PATH 探索に落ちる")
    func resolveKanataRelativeNotExists() throws {
        let result = try ExecutableResolver.resolveKanata(
            argv0: "./missing/kanata",
            path: "/opt/homebrew/bin",
            currentDirectory: "/home/user",
            fileExists: { $0 == "/opt/homebrew/bin/kanata" }
        )
        #expect(result == "/opt/homebrew/bin/kanata")
    }

    // MARK: - resolveKanata: PATH 探索系

    @Test("resolveKanata: 名前のみ指定時は PATH を先頭から探索する")
    func resolveKanataNameOnly() throws {
        // PATH の最初のディレクトリで見つかる
        let result = try ExecutableResolver.resolveKanata(
            argv0: "kanata",
            path: "/usr/local/bin:/usr/bin",
            currentDirectory: "/tmp",
            fileExists: { $0 == "/usr/local/bin/kanata" }
        )
        #expect(result == "/usr/local/bin/kanata")
    }

    @Test("resolveKanata: PATH の後続ディレクトリで見つかる")
    func resolveKanataNameOnlySecondDir() throws {
        let result = try ExecutableResolver.resolveKanata(
            argv0: "kanata",
            path: "/usr/local/bin:/usr/bin",
            currentDirectory: "/tmp",
            fileExists: { $0 == "/usr/bin/kanata" }
        )
        #expect(result == "/usr/bin/kanata")
    }

    // MARK: - resolveKanata: 欠損エラー系

    @Test("resolveKanata: どこにも見つからない場合は notFound を throw する")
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

    @Test("resolveKanata: PATH が nil のとき絶対パスも実在しなければ notFound")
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

    // MARK: - resolveSibling: 正常系

    @Test("resolveSibling: 兄弟バイナリが実在する場合はパスを返す")
    func resolveSiblingExists() throws {
        let result = try ExecutableResolver.resolveSibling(
            kanataPath: "/usr/local/bin/kanata",
            name: "kanata-netd",
            fileExists: { $0 == "/usr/local/bin/kanata-netd" }
        )
        #expect(result == "/usr/local/bin/kanata-netd")
    }

    @Test("resolveSibling: pod-shim の解決も同様に動く")
    func resolveSiblingPodShim() throws {
        let result = try ExecutableResolver.resolveSibling(
            kanataPath: "/opt/homebrew/bin/kanata",
            name: "kanata-pod-shim",
            fileExists: { $0 == "/opt/homebrew/bin/kanata-pod-shim" }
        )
        #expect(result == "/opt/homebrew/bin/kanata-pod-shim")
    }

    // MARK: - resolveSibling: 欠損エラー系

    @Test("resolveSibling: 兄弟バイナリが実在しない場合は siblingNotFound を throw する")
    func resolveSiblingNotFound() throws {
        #expect(throws: ExecutableResolverError.self) {
            try ExecutableResolver.resolveSibling(
                kanataPath: "/usr/local/bin/kanata",
                name: "kanata-netd",
                fileExists: { _ in false }
            )
        }
    }

    @Test("resolveSibling: エラーに欠損バイナリ名とディレクトリが含まれる")
    func resolveSiblingNotFoundMessage() throws {
        do {
            _ = try ExecutableResolver.resolveSibling(
                kanataPath: "/usr/local/bin/kanata",
                name: "kanata-netd",
                fileExists: { _ in false }
            )
            Issue.record("throw されるべきだった")
        } catch ExecutableResolverError.siblingNotFound(let name, let dir) {
            #expect(name == "kanata-netd")
            #expect(dir == "/usr/local/bin")
        } catch {
            Issue.record("予期しないエラー: \(error)")
        }
    }
}
