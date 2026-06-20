// Sources/ClusterManager/GwImagePathResolver.swift
//
// gw-image OCI Layout ディレクトリの絶対パスを解決する。
// brew レイアウトと dev レイアウトの両方に対応し、
// explicit 指定がある場合はその検証を行う。
// ProbePathResolver と同型(read-only バンドル資産の解決)。

import Foundation

// MARK: - エラー定義

/// GwImagePathResolver が発生させるエラー。
public enum GwImagePathError: Error, CustomStringConvertible {

    /// gw-image OCI Layout ディレクトリがいずれのパスにも見つからなかった。
    case notFound(searched: [String])

    public var description: String {
        switch self {
        case .notFound(let searched):
            let list = searched.map { "  - \($0)" }.joined(separator: "\n")
            return """
            gw-image OCI Layout ディレクトリが見つかりません。以下のパスを探索しました:
            \(list)
            brew インストールが正しいか、または .artifacts/gw-image が存在するか確認してください。
            """
        }
    }
}

// MARK: - GwImagePathResolver

/// gw-image OCI Layout ディレクトリの絶対パスを解決・検証するユーティリティ。
///
/// gateway は gw-image が見つからない場合でもレジストリから pull できるため、
/// 呼び出し元は throw を握りつぶして空文字列を渡してもよい(fail-fast は任意)。
public enum GwImagePathResolver {

    /// gw-image OCI Layout ディレクトリの絶対パスを解決・検証して返す。
    ///
    /// - explicit が非空: baseDir 基準で絶対化し、ディレクトリの実在を検証して返す。
    /// - explicit が空: 次の順でディレクトリの実在を確認し、見つかったパスを返す。
    ///   ① `<kanataBinaryPath の親>/../share/kanata/gw-image` (brew レイアウト)
    ///   ② `<baseDir>/.artifacts/gw-image` (dev レイアウト、Makefile 出力先)
    ///   どちらにも無ければ `GwImagePathError.notFound(searched:)` を throw する。
    ///
    /// - Parameters:
    ///   - explicit: 明示的に指定された gw-image ディレクトリパス。空文字列なら自動検出。
    ///   - kanataBinaryPath: kanata バイナリの絶対パス。brew レイアウト検出に使用。
    ///   - baseDir: 相対パスの基準ディレクトリ(通常はクラスタ起動時の cwd)。
    ///   - fileManager: ディレクトリ実在確認に使う FileManager。テスト注入用。
    /// - Returns: gw-image OCI Layout ディレクトリの絶対パス。
    /// - Throws: `GwImagePathError.notFound` — いずれのパスにも見つからない場合。
    public static func resolve(
        explicit: String,
        kanataBinaryPath: String,
        baseDir: String,
        fileManager: FileManager = .default
    ) throws -> String {
        if !explicit.isEmpty {
            let dir = absolute(path: explicit, baseDir: baseDir)
            guard isDirectory(dir, fileManager) else {
                throw GwImagePathError.notFound(searched: [dir])
            }
            return dir
        }

        var searched: [String] = []

        // ① brew レイアウト: <binDir>/../share/kanata/gw-image
        let binDir = (kanataBinaryPath as NSString).deletingLastPathComponent
        let brewDir = URL(fileURLWithPath: "\(binDir)/../share/kanata/gw-image")
            .standardized.path
        searched.append(brewDir)
        if isDirectory(brewDir, fileManager) {
            return brewDir
        }

        // ② dev レイアウト: <baseDir>/.artifacts/gw-image
        let devDir = "\(baseDir)/.artifacts/gw-image"
        searched.append(devDir)
        if isDirectory(devDir, fileManager) {
            return devDir
        }

        throw GwImagePathError.notFound(searched: searched)
    }

    // MARK: - Private

    private static func isDirectory(_ path: String, _ fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// "/" 始まりなら変更なし。そうでなければ baseDir + "/" + path で絶対化する。
    private static func absolute(path: String, baseDir: String) -> String {
        guard !path.hasPrefix("/") else { return path }
        return "\(baseDir)/\(path)"
    }
}
