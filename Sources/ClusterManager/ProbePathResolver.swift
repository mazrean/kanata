// Sources/ClusterManager/ProbePathResolver.swift
//
// kanata-probe バイナリを含むホスト側ディレクトリの絶対パスを解決する。
// brew レイアウトと dev レイアウトの両方に対応し、
// explicit 指定がある場合はその検証を行う。

import Foundation

// MARK: - エラー定義

/// ProbePathResolver が発生させるエラー。
public enum ProbePathError: Error, CustomStringConvertible {

    /// kanata-probe バイナリがいずれのパスにも見つからなかった。
    case notFound(searched: [String])

    public var description: String {
        switch self {
        case .notFound(let searched):
            let list = searched.map { "  - \($0)" }.joined(separator: "\n")
            return """
            kanata-probe バイナリが見つかりません。以下のパスを探索しました:
            \(list)
            brew インストールが正しいか、または .build/kanata-probe が存在するか確認してください。
            """
        }
    }
}

// MARK: - ProbePathResolver

/// kanata-probe バイナリを含むホスト側ディレクトリの絶対パスを解決・検証するユーティリティ。
///
/// 純粋関数的に設計されており、FileManager を注入可能にすることで
/// ユニットテストを容易にしている。
public enum ProbePathResolver {

    /// kanata-probe バイナリを含むホスト側ディレクトリの絶対パスを解決・検証して返す。
    ///
    /// - explicit が非空: baseDir 基準で絶対化し、その中に kanata-probe が
    ///   在ることを検証してディレクトリの絶対パスを返す。
    /// - explicit が空: 次の順で kanata-probe の実在を確認し、見つかった
    ///   ディレクトリの絶対パスを返す。
    ///   ① `<kanataBinaryPath の親>/../share/kanata/probe` (brew レイアウト)
    ///   ② `baseDir/.build/kanata-probe` (dev レイアウト、Makefile 出力先)
    ///   どちらにも無ければ `ProbePathError.notFound(searched:)` を throw する。
    ///
    /// - Parameters:
    ///   - explicit: 明示的に指定された probe ディレクトリパス。空文字列なら自動検出。
    ///   - kanataBinaryPath: kanata バイナリの絶対パス。brew レイアウト検出に使用。
    ///   - baseDir: 相対パスの基準ディレクトリ(通常はクラスタ起動時の cwd)。
    ///   - fileManager: ファイル実在確認に使う FileManager。テスト注入用。
    /// - Returns: kanata-probe バイナリを含むディレクトリの絶対パス。
    /// - Throws: `ProbePathError.notFound` — いずれのパスにも見つからない場合。
    public static func resolve(
        explicit: String,
        kanataBinaryPath: String,
        baseDir: String,
        fileManager: FileManager = .default
    ) throws -> String {
        if !explicit.isEmpty {
            // explicit 指定: baseDir 基準で絶対化し kanata-probe の実在を検証
            let dir = absolute(path: explicit, baseDir: baseDir)
            let probe = (dir as NSString).appendingPathComponent("kanata-probe")
            guard fileManager.fileExists(atPath: probe) else {
                throw ProbePathError.notFound(searched: [probe])
            }
            return dir
        }

        // 自動検出: brew レイアウト → dev レイアウトの順に探索
        var searched: [String] = []

        // ① brew レイアウト: <binDir>/../share/kanata/probe/kanata-probe
        let binDir = (kanataBinaryPath as NSString).deletingLastPathComponent
        let brewDir = URL(fileURLWithPath: "\(binDir)/../share/kanata/probe")
            .standardized.path
        let brewProbe = (brewDir as NSString).appendingPathComponent("kanata-probe")
        searched.append(brewProbe)
        if fileManager.fileExists(atPath: brewProbe) {
            return brewDir
        }

        // ② dev レイアウト: baseDir/.build/kanata-probe/kanata-probe
        let devDir = "\(baseDir)/.build/kanata-probe"
        let devProbe = (devDir as NSString).appendingPathComponent("kanata-probe")
        searched.append(devProbe)
        if fileManager.fileExists(atPath: devProbe) {
            return devDir
        }

        // 全滅
        throw ProbePathError.notFound(searched: searched)
    }

    // MARK: - Private

    /// "/" 始まりなら変更なし。そうでなければ baseDir + "/" + path で絶対化する。
    private static func absolute(path: String, baseDir: String) -> String {
        guard !path.hasPrefix("/") else { return path }
        return "\(baseDir)/\(path)"
    }
}
