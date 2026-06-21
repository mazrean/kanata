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

    /// launchd node ラベル (= "io.kanata.kanata.<name>")
    public var nodeLabel: String       { "io.kanata.kanata.\(name)" }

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

    /// node launchd plist パス (= "~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist")
    public var nodePlistPath: String    { "\(stateDir)/io.kanata.kanata.\(name).plist" }

    // MARK: - kubeconfig 名前

    /// kubeconfig context 名 (= "kanata-<name>")
    public var contextName: String      { "kanata-\(name)" }

    /// kubeconfig cluster 名 (= "kanata-<name>")
    public var kubeClusterName: String  { "kanata-\(name)" }

    /// kubeconfig user 名 (= "kanata-<name>-admin")
    public var kubeUserName: String     { "kanata-\(name)-admin" }

    // MARK: - per-node 導出ヘルパ (純粋関数)

    /// kind 流のワーカーノード名を返す。
    ///
    /// 1番目は `<cluster>-worker`、2番目以降は `<cluster>-worker2`, `<cluster>-worker3`, …
    ///
    /// - Parameter workerIndex: 0 始まりのワーカー連番 (0 → `<cluster>-worker`, 1 → `<cluster>-worker2`, …)。
    /// - Returns: ワーカーノード名文字列。
    public func workerNodeName(workerIndex: Int) -> String {
        if workerIndex == 0 {
            return "\(name)-worker"
        } else {
            return "\(name)-worker\(workerIndex + 1)"
        }
    }

    /// ノードの gateway IP を返す。
    ///
    /// ADR-0023 D-3 の規則: control-plane(host)=`.5`、worker は `.6`, `.7`, …
    ///   - nodeIndex=0 → `.5` (control-plane/host)
    ///   - nodeIndex=1 → `.6` (1番目 worker)
    ///   - nodeIndex=2 → `.7` (2番目 worker)
    ///
    /// - Parameters:
    ///   - subnet: サブネット文字列 ("192.168.<N>.0" 形式)。
    ///   - nodeIndex: 0 始まりのノード連番 (0=control-plane, 1=worker1, …)。
    /// - Returns: gateway IP 文字列 ("192.168.<N>.<M>" 形式)。
    public static func gatewayIP(subnet: String, nodeIndex: Int) -> String {
        // subnet は "192.168.<N>.0" 形式。末尾の "0" を host octet に置換する。
        let prefix = subnet.hasSuffix(".0") ? String(subnet.dropLast(1)) : subnet + "."
        let hostOctet = 5 + nodeIndex
        return "\(prefix)\(hostOctet)"
    }

    /// ノードの kubelet ポートを返す。
    ///
    /// - Parameters:
    ///   - base: クラスタの base kubelet ポート (`ClusterDescriptor.kubeletPort`)。
    ///   - nodeIndex: 0 始まりのノード連番 (0=control-plane, 1=worker1, …)。
    /// - Returns: そのノードの kubelet ポート番号。
    public static func kubeletPort(base: Int, nodeIndex: Int) -> Int {
        return base + nodeIndex
    }

    // MARK: - LoadBalancer VIP 導出ヘルパ (純粋関数)

    /// LoadBalancer Service VIP プール全体を IP 文字列の配列で返す。
    ///
    /// VIP プールは `subnet` の末尾オクテットを `start`〜`end` に置換したアドレス列。
    /// デフォルト値 (start=200, end=250) は `ClusterDescriptor.loadBalancerVIPStart/End` の
    /// デフォルトと対応している。
    ///
    /// - Parameters:
    ///   - subnet: サブネット文字列 ("192.168.<N>.0" 形式)。
    ///   - start:  末尾オクテットの開始値 (含む)。デフォルト 200。
    ///   - end:    末尾オクテットの終了値 (含む)。デフォルト 250。
    /// - Returns: VIP 文字列の配列 (start から end まで順番に)。
    ///            `start > end` の場合や `subnet` のフォーマットが不正な場合は空配列。
    public static func loadBalancerVIPs(subnet: String, start: Int = 200, end: Int = 250) -> [String] {
        guard start <= end else { return [] }
        var parts = subnet.split(separator: ".").map(String.init)
        guard parts.count == 4 else { return [] }
        return (start...end).map { octet in
            parts[3] = "\(octet)"
            return parts.joined(separator: ".")
        }
    }

    /// LoadBalancer Service VIP を index 指定で返す。
    ///
    /// `loadBalancerVIPs(subnet:start:end:)` の要素単体アクセス版。
    /// B1(LoadBalancer) チームが VIP を1つずつ払い出す際に使う。
    ///
    /// - Parameters:
    ///   - subnet: サブネット文字列 ("192.168.<N>.0" 形式)。
    ///   - index:  0 始まりのプール内インデックス。
    ///   - start:  末尾オクテットの開始値 (含む)。デフォルト 200。
    ///   - end:    末尾オクテットの終了値 (含む)。デフォルト 250。
    /// - Returns: VIP 文字列。`index` が範囲外の場合や `subnet` フォーマット不正の場合は `nil`。
    public static func loadBalancerVIP(subnet: String, index: Int, start: Int = 200, end: Int = 250) -> String? {
        let octet = start + index
        guard octet <= end else { return nil }
        var parts = subnet.split(separator: ".").map(String.init)
        guard parts.count == 4 else { return nil }
        parts[3] = "\(octet)"
        return parts.joined(separator: ".")
    }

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
