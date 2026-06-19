// Sources/ClusterManager/ExecutableResolver.swift
//
// kanata 実行バイナリの絶対パスを堅牢に解決し、
// 兄弟バイナリ kanata-netd / kanata-pod-shim のパスを検証して返す。

import Foundation

// MARK: - エラー定義

/// ExecutableResolver が発生させるエラー。
public enum ExecutableResolverError: Error, CustomStringConvertible {

    /// kanata バイナリが argv0 にも PATH にも見つからなかった。
    case notFound(argv0: String)

    /// 兄弟バイナリが実在しない。
    case siblingNotFound(name: String, dir: String)

    public var description: String {
        switch self {
        case .notFound(let argv0):
            return """
            kanata バイナリが見つかりません (argv0="\(argv0)")。\
            PATH に kanata が含まれているか確認してください。
            """
        case .siblingNotFound(let name, let dir):
            return """
            兄弟バイナリ "\(name)" が "\(dir)" に存在しません。\
            kanata・kanata-netd・kanata-pod-shim が同じディレクトリに揃っているか確認してください。
            """
        }
    }
}

// MARK: - ExecutableResolver

/// kanata 実行バイナリのパス解決と兄弟バイナリ検証を行うユーティリティ。
///
/// 純粋関数的に設計されており、入力(argv0 / PATH / FileManager 相当)を
/// 注入可能にすることでユニットテストを容易にしている。
public struct ExecutableResolver {

    // MARK: - kanata 本体のパス解決

    /// argv0 から kanata バイナリの絶対パスを解決する。
    ///
    /// 解決アルゴリズム:
    /// 1. argv0 が絶対パス **かつ** 実在する → そのまま返す。
    /// 2. argv0 が絶対パスだが実在しない → ③へ落ちる(バグの肝: 素通りしない)。
    /// 3. argv0 が相対パスなら `currentDirectory` 基準で絶対化し実在確認。
    /// 4. PATH を先頭から走査して "kanata" を探す。
    /// 5. 全滅なら `.notFound` を throw する。
    ///
    /// - Parameters:
    ///   - argv0: `CommandLine.arguments[0]` 相当の文字列。
    ///   - path: 探索に使う PATH 文字列。デフォルトは `ProcessInfo.processInfo.environment["PATH"]`。
    ///   - currentDirectory: 相対パス解決に使うディレクトリ。デフォルトは `FileManager.default.currentDirectoryPath`。
    ///   - fileExists: ファイル実在確認クロージャ。テスト時に差し替える。
    /// - Returns: 実在が確認された kanata バイナリの絶対パス。
    /// - Throws: `ExecutableResolverError.notFound` — バイナリが見つからない場合。
    public static func resolveKanata(
        argv0: String,
        path: String? = ProcessInfo.processInfo.environment["PATH"],
        currentDirectory: String = FileManager.default.currentDirectoryPath,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) throws -> String {
        // ① 絶対パスかつ実在する
        if argv0.hasPrefix("/") && fileExists(argv0) {
            return argv0
        }

        // ② 相対パス (スラッシュを含むが絶対でない) → currentDirectory 基準で絶対化
        if argv0.contains("/") && !argv0.hasPrefix("/") {
            let raw = (currentDirectory as NSString).appendingPathComponent(argv0)
            // "." や ".." を除去して正規化する
            let resolved = URL(fileURLWithPath: raw).standardized.path
            if fileExists(resolved) {
                return resolved
            }
        }

        // ③ PATH を走査して "kanata" を探す
        let binaryName = (argv0 as NSString).lastPathComponent
        let searchName = binaryName.isEmpty ? "kanata" : binaryName
        if let pathValue = path {
            for dir in pathValue.split(separator: ":", omittingEmptySubsequences: true) {
                let candidate = (String(dir) as NSString).appendingPathComponent(searchName)
                if fileExists(candidate) {
                    return candidate
                }
            }
        }

        // ④ 全滅
        throw ExecutableResolverError.notFound(argv0: argv0)
    }

    // MARK: - 兄弟バイナリのパス解決

    /// kanata と同じディレクトリにある兄弟バイナリのパスを返す。
    ///
    /// - Parameters:
    ///   - kanataPath: `resolveKanata` が返した kanata バイナリの絶対パス。
    ///   - name: 兄弟バイナリ名 (例: "kanata-netd")。
    ///   - fileExists: ファイル実在確認クロージャ。テスト時に差し替える。
    /// - Returns: 実在が確認された兄弟バイナリの絶対パス。
    /// - Throws: `ExecutableResolverError.siblingNotFound` — 兄弟バイナリが存在しない場合。
    public static func resolveSibling(
        kanataPath: String,
        name: String,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) throws -> String {
        let dir = (kanataPath as NSString).deletingLastPathComponent
        let siblingPath = (dir as NSString).appendingPathComponent(name)
        guard fileExists(siblingPath) else {
            throw ExecutableResolverError.siblingNotFound(name: name, dir: dir)
        }
        return siblingPath
    }
}
