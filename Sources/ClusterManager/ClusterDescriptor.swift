// Sources/ClusterManager/ClusterDescriptor.swift
//
// ディスクに永続化されるクラスタメタデータ。
// cluster.json として ~/.kanata/clusters/<name>/cluster.json に保存される。

import Foundation

/// クラスタのメタデータ。`ClusterPaths.clusterMetadataPath` に JSON として永続化される。
public struct ClusterDescriptor: Codable, Sendable {
    /// サニタイズ済みクラスタ名 ([a-z0-9-], 63 文字以内)
    public var name: String

    /// vmnet サブネットベース (例: "192.168.100.0")
    public var subnet: String

    /// kubelet HTTPS ポート (10250〜10349 の範囲)
    public var kubeletPort: Int

    /// kubeconfig context 名 (= "kanata-<name>")
    public var contextName: String

    /// netd Mach service 名 (= "io.kanata.netd.<name>")
    public var netdServiceName: String

    /// launchd netd ラベル (= "io.kanata.netd.<name>")
    public var netdLabel: String

    /// launchd node ラベル (= "io.kanata.kanata.<name>")
    public var nodeLabel: String

    /// 状態ルートディレクトリ (= "~/.kanata/clusters/<name>/")
    public var stateDir: String

    /// クラスタ作成日時 (ISO 8601)
    public var createdAt: Date

    /// クラスタ状態
    public var status: ClusterStatus

    // MARK: - CP 用フィールド (v1 では固定値、将来の拡張に備えて保持)

    /// Kubernetes service CIDR (v1 デフォルト: "10.96.0.0/12")
    public var serviceCIDR: String

    /// クラスタドメイン (v1 デフォルト: "cluster.local")
    public var clusterDomain: String

    /// CoreDNS / kube-dns の ClusterIP (v1 デフォルト: "10.96.0.10")
    public var clusterDNS: String

    public init(
        name: String,
        subnet: String,
        kubeletPort: Int,
        contextName: String,
        netdServiceName: String,
        netdLabel: String,
        nodeLabel: String,
        stateDir: String,
        createdAt: Date,
        status: ClusterStatus,
        serviceCIDR: String = "10.96.0.0/12",
        clusterDomain: String = "cluster.local",
        clusterDNS: String = "10.96.0.10"
    ) {
        self.name = name
        self.subnet = subnet
        self.kubeletPort = kubeletPort
        self.contextName = contextName
        self.netdServiceName = netdServiceName
        self.netdLabel = netdLabel
        self.nodeLabel = nodeLabel
        self.stateDir = stateDir
        self.createdAt = createdAt
        self.status = status
        self.serviceCIDR = serviceCIDR
        self.clusterDomain = clusterDomain
        self.clusterDNS = clusterDNS
    }
}

public enum ClusterStatus: String, Codable, Sendable {
    case creating   // create cluster 実行中
    case running    // launchd 登録済み・プロセス稼働中
    case stopped    // launchd bootout 済み
    case deleting   // delete cluster 実行中
}
