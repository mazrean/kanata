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

    public var description: String {
        switch self {
        case .notFound(let path):
            return "artifact path not found: '\(path)' — check that the path exists and kanata is launched from the correct working directory"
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
    ///   - artifactsDir: 成果物ディレクトリのパス(相対または絶対)。
    ///   - baseDir: 相対パスの基準ディレクトリ。通常は `FileManager.default.currentDirectoryPath`。
    ///   - fileManager: 実在検証に使う FileManager。テスト注入用。
    /// - Returns: 絶対化・検証済みの `ResolvedArtifactPaths`。
    /// - Throws: パスが存在しない場合は `ArtifactPathError.notFound(path:)`。
    public static func resolve(
        kernelPath: String,
        natKernelPath: String,
        artifactsDir: String,
        baseDir: String,
        fileManager: FileManager = .default
    ) throws -> ResolvedArtifactPaths {
        let absKernel      = absolute(path: kernelPath,    baseDir: baseDir)
        let absNatKernel   = absolute(path: natKernelPath, baseDir: baseDir)
        let absArtifacts   = absolute(path: artifactsDir,  baseDir: baseDir)

        // kernel / nat-kernel はファイルとして検証
        guard fileManager.isReadableFile(atPath: absKernel) else {
            throw ArtifactPathError.notFound(path: absKernel)
        }
        guard fileManager.isReadableFile(atPath: absNatKernel) else {
            throw ArtifactPathError.notFound(path: absNatKernel)
        }

        // artifacts-dir はディレクトリとして検証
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

    /// "/" 始まりなら変更なし。そうでなければ baseDir + "/" + path で絶対化する。
    private static func absolute(path: String, baseDir: String) -> String {
        guard !path.hasPrefix("/") else { return path }
        return "\(baseDir)/\(path)"
    }
}
