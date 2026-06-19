// Sources/ClusterManager/ClusterPaths.swift
//
// クラスタ名から全パス・ラベル・名前を導出する純粋な計算プロパティ群。
// 他モジュールは絶対にパスをハードコードせず、必ずここを通す。

import Foundation

/// クラスタ名から全パス・ラベル・名前を導出する値型。
/// 他モジュールは必ずこの型を経由してパスを取得する。
public struct ClusterPaths: Sendable {
    /// サニタイズ済みクラスタ名
    public let name: String
    private let home: String

    /// - Parameters:
    ///   - name: クラスタ名。`validate(name:)` を通過しなければ `ClusterNameError` を throw する。
    ///   - home: ホームディレクトリ。デフォルトは `NSHomeDirectory()`。
    public init(name: String, home: String = NSHomeDirectory()) throws {
        try ClusterPaths.validate(name: name)
        self.name = name
        self.home = home
    }

    // MARK: - launchd / Mach service

    /// launchd netd ラベル (= "io.kanata.netd.<name>")
    public var netdLabel: String       { "io.kanata.netd.\(name)" }

    /// launchd node ラベル (= "io.kanata.kanata.<name>")
    public var nodeLabel: String       { "io.kanata.kanata.\(name)" }

    /// netd Mach service 名 (= "io.kanata.netd.<name>")
    public var netdServiceName: String { "io.kanata.netd.\(name)" }

    // MARK: - ディレクトリ / ファイルパス

    /// クラスタ群のルートディレクトリ (= "~/.kanata/clusters")
    public var clustersRoot: String     { "\(home)/.kanata/clusters" }

    /// このクラスタの状態ルートディレクトリ (= "~/.kanata/clusters/<name>")
    public var stateDir: String         { "\(clustersRoot)/\(name)" }

    /// ランタイムファイル置き場 (= "~/.kanata/clusters/<name>/run")
    public var runDir: String           { "\(stateDir)/run" }

    /// PKI ファイル置き場 (= "~/.kanata/clusters/<name>/pki")
    public var pkiDir: String           { "\(stateDir)/pki" }

    /// static pod manifest 置き場 (= "~/.kanata/clusters/<name>/static-pods")
    public var staticPodsDir: String    { "\(stateDir)/static-pods" }

    /// CoreDNS 設定ディレクトリ (= "~/.kanata/clusters/<name>/run/coredns")
    public var coreDNSConfigDir: String { "\(runDir)/coredns" }

    /// admin kubeconfig パス (= "~/.kanata/clusters/<name>/admin.kubeconfig")
    public var adminKubeconfigPath: String { "\(stateDir)/admin.kubeconfig" }

    /// クラスタメタデータ JSON パス (= "~/.kanata/clusters/<name>/cluster.json")
    public var clusterMetadataPath: String { "\(stateDir)/cluster.json" }

    /// netd launchd plist パス (= "~/.kanata/clusters/<name>/io.kanata.netd.<name>.plist")
    public var netdPlistPath: String    { "\(stateDir)/io.kanata.netd.\(name).plist" }

    /// node launchd plist パス (= "~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist")
    public var nodePlistPath: String    { "\(stateDir)/io.kanata.kanata.\(name).plist" }

    // MARK: - kubeconfig 名前

    /// kubeconfig context 名 (= "kanata-<name>")
    public var contextName: String      { "kanata-\(name)" }

    /// kubeconfig cluster 名 (= "kanata-<name>")
    public var kubeClusterName: String  { "kanata-\(name)" }

    /// kubeconfig user 名 (= "kanata-<name>-admin")
    public var kubeUserName: String     { "kanata-\(name)-admin" }

    // MARK: - バリデーション

    /// クラスタ名が命名規則を満たすか検証する。
    ///
    /// 規則:
    /// - 使用可能文字: `[a-z0-9-]`
    /// - 長さ: 1〜63 文字
    /// - 先頭・末尾はハイフン不可
    ///
    /// 満たさない場合は `ClusterNameError` を throw する。
    /// 全モジュールはサニタイズ済み名前を使う唯一の検証関数。
    public static func validate(name: String) throws {
        guard !name.isEmpty else {
            throw ClusterNameError(description: "cluster name must not be empty")
        }
        guard name.count <= 63 else {
            throw ClusterNameError(
                description: "cluster name '\(name)' exceeds 63 characters (got \(name.count))"
            )
        }
        guard name.first != "-" && name.last != "-" else {
            throw ClusterNameError(
                description: "cluster name '\(name)' must not start or end with a hyphen"
            )
        }
        let pattern = "^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$"
        let regex = try! NSRegularExpression(pattern: pattern)
        let range = NSRange(name.startIndex..., in: name)
        guard regex.firstMatch(in: name, range: range) != nil else {
            throw ClusterNameError(
                description: "cluster name '\(name)' contains invalid characters — only [a-z0-9-] are allowed"
            )
        }
    }
}

/// クラスタ名が命名規則を満たさない場合に throw されるエラー。
public struct ClusterNameError: Error, CustomStringConvertible {
    public let description: String

    public init(description: String) {
        self.description = description
    }
}
