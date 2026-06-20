// Sources/ClusterManager/ArtifactPaths.swift
//
// kanata 起動時の cwd を基準にカーネル/成果物パスを絶対化し実在を検証する。
// WorkingDirectory(クラスタ状態ディレクトリ)基準ではない点に注意。

import Foundation

/// 絶対化・検証済みのカーネル/成果物パスを保持する値型。
public struct ResolvedArtifactPaths: Sendable {
    /// 絶対化済みカーネルイメージパス
    public let kernelPath: String

    /// 絶対化済み NAT カーネルイメージパス
    public let natKernelPath: String

    /// 絶対化済み成果物ディレクトリパス
    public let artifactsDir: String
}

/// カーネル/成果物パスが見つからない場合に throw されるエラー。
public enum ArtifactPathError: Error, CustomStringConvertible {
    case notFound(path: String)
    /// 相対パス解決で複数候補(dev cwd / brew レイアウト)を探索しても見つからなかった。
    case notFoundSearched(searched: [String])

    public var description: String {
        switch self {
        case .notFound(let path):
            return "artifact path not found: '\(path)' — check that the path exists and kanata is launched from the correct working directory"
        case .notFoundSearched(let searched):
            let list = searched.map { "  - \($0)" }.joined(separator: "\n")
            return """
            artifact path not found. 以下のパスを探索しました:
            \(list)
            brew インストールが正しいか、または cwd 基準で .artifacts/... が存在するか確認してください。
            """
        }
    }
}

/// カーネル/成果物パスの絶対化と実在検証を行うユーティリティ。
public enum ArtifactPaths {

    /// 相対パスを絶対化し、ファイル/ディレクトリとして実在を検証して返す。
    ///
    /// - Parameters:
    ///   - kernelPath: カーネルイメージのパス(相対または絶対)。
    ///   - natKernelPath: NAT カーネルイメージのパス(相対または絶対)。
    ///   - artifactsDir: 成果物ディレクトリのパス(相対または絶対)。書込キャッシュなので read-only な
    ///     brew prefix には解決しない(呼び出し元が書込可能なパスを渡すこと)。
    ///   - baseDir: 相対パスの基準ディレクトリ。通常は `FileManager.default.currentDirectoryPath`。
    ///   - kanataBinaryPath: kanata バイナリの絶対パス。kernel/nat-kernel の brew レイアウト
    ///     (`<binDir>/../share/kanata/...`)フォールバック検出に使う。
    ///   - fileManager: 実在検証に使う FileManager。テスト注入用。
    /// - Returns: 絶対化・検証済みの `ResolvedArtifactPaths`。
    /// - Throws: パスが存在しない場合は `ArtifactPathError.notFound(path:)` または
    ///   `.notFoundSearched(searched:)`。
    public static func resolve(
        kernelPath: String,
        natKernelPath: String,
        artifactsDir: String,
        baseDir: String,
        kanataBinaryPath: String,
        fileManager: FileManager = .default
    ) throws -> ResolvedArtifactPaths {
        // kernel / nat-kernel は read-only バンドル資産: dev(cwd 相対)→ brew レイアウトの順で解決。
        let absKernel = try resolveBundledFile(
            path: kernelPath, brewSubpath: "kernel/vmlinux",
            baseDir: baseDir, kanataBinaryPath: kanataBinaryPath, fileManager: fileManager
        )
        let absNatKernel = try resolveBundledFile(
            path: natKernelPath, brewSubpath: "nat-kernel/vmlinux",
            baseDir: baseDir, kanataBinaryPath: kanataBinaryPath, fileManager: fileManager
        )

        // artifacts-dir は書込キャッシュ。brew prefix へは解決せず cwd 基準で絶対化しディレクトリ検証する。
        let absArtifacts = absolute(path: artifactsDir, baseDir: baseDir)
        var isDir: ObjCBool = false
        let exists = fileManager.fileExists(atPath: absArtifacts, isDirectory: &isDir)
        guard exists && isDir.boolValue else {
            throw ArtifactPathError.notFound(path: absArtifacts)
        }

        return ResolvedArtifactPaths(
            kernelPath:    absKernel,
            natKernelPath: absNatKernel,
            artifactsDir:  absArtifacts
        )
    }

    // MARK: - Private

    /// read-only バンドルファイル(kernel/nat-kernel)を解決する。
    /// - 絶対パス: そのまま検証して返す。
    /// - 相対パス: ① `<baseDir>/<path>` (dev cwd) → ② `<binDir>/../share/kanata/<brewSubpath>` (brew) の順。
    private static func resolveBundledFile(
        path: String,
        brewSubpath: String,
        baseDir: String,
        kanataBinaryPath: String,
        fileManager: FileManager
    ) throws -> String {
        if path.hasPrefix("/") {
            guard fileManager.isReadableFile(atPath: path) else {
                throw ArtifactPathError.notFound(path: path)
            }
            return path
        }

        var searched: [String] = []

        // ① dev レイアウト: baseDir 相対
        let devPath = "\(baseDir)/\(path)"
        searched.append(devPath)
        if fileManager.isReadableFile(atPath: devPath) { return devPath }

        // ② brew レイアウト: <binDir>/../share/kanata/<brewSubpath>
        let binDir = (kanataBinaryPath as NSString).deletingLastPathComponent
        let brewPath = URL(fileURLWithPath: "\(binDir)/../share/kanata/\(brewSubpath)")
            .standardized.path
        searched.append(brewPath)
        if fileManager.isReadableFile(atPath: brewPath) { return brewPath }

        throw ArtifactPathError.notFoundSearched(searched: searched)
    }

    /// "/" 始まりなら変更なし。そうでなければ baseDir + "/" + path で絶対化する。
    private static func absolute(path: String, baseDir: String) -> String {
        guard !path.hasPrefix("/") else { return path }
        return "\(baseDir)/\(path)"
    }
}
