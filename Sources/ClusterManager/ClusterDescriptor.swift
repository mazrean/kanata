// Sources/ClusterManager/ClusterDescriptor.swift
//
// ディスクに永続化されるクラスタメタデータ。
// cluster.json として ~/.kanata/clusters/<name>/cluster.json に保存される。

import Foundation

// MARK: - NodeRole

/// 仮想ノードのロール。ADR-0023 D-7。
public enum NodeRole: String, Codable, Sendable {
    case controlPlane
    case worker
}

// MARK: - NodeDescriptor

/// 1ノード分のメタデータ。`ClusterDescriptor.nodes` に格納される。ADR-0023 D-7。
public struct NodeDescriptor: Codable, Sendable, Equatable {
    /// ノード名 (例: ホスト名, "<cluster>-worker", "<cluster>-worker2")
    public var name: String

    /// ノードのロール
    public var role: NodeRole

    /// kubelet HTTPS ポート (base, base+1, ...)
    public var kubeletPort: Int

    /// gateway VM の IP アドレス (フル IP。例: "192.168.100.5", "192.168.100.6")
    public var gatewayIP: String

    /// kind 互換の extraPortMappings。ホスト側ポート ↔ コンテナ側ポートの対応。
    ///
    /// 後方互換: このフィールドを持たない既存の cluster.json をデコードした場合、
    /// 空配列となる。
    public var extraPortMappings: [ExtraPortMapping]

    public init(
        name: String,
        role: NodeRole,
        kubeletPort: Int,
        gatewayIP: String,
        extraPortMappings: [ExtraPortMapping] = []
    ) {
        self.name = name
        self.role = role
        self.kubeletPort = kubeletPort
        self.gatewayIP = gatewayIP
        self.extraPortMappings = extraPortMappings
    }

    // MARK: - Codable (後方互換)

    private enum CodingKeys: String, CodingKey {
        case name, role, kubeletPort, gatewayIP, extraPortMappings
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name              = try c.decode(String.self,   forKey: .name)
        role              = try c.decode(NodeRole.self,  forKey: .role)
        kubeletPort       = try c.decode(Int.self,       forKey: .kubeletPort)
        gatewayIP         = try c.decode(String.self,   forKey: .gatewayIP)
        // 後方互換: 旧 cluster.json は extraPortMappings を持たないので decodeIfPresent
        extraPortMappings = try c.decodeIfPresent([ExtraPortMapping].self, forKey: .extraPortMappings) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name,              forKey: .name)
        try c.encode(role,              forKey: .role)
        try c.encode(kubeletPort,       forKey: .kubeletPort)
        try c.encode(gatewayIP,         forKey: .gatewayIP)
        try c.encode(extraPortMappings, forKey: .extraPortMappings)
    }
}

/// クラスタのメタデータ。`ClusterPaths.clusterMetadataPath` に JSON として永続化される。
public struct ClusterDescriptor: Sendable {
    /// サニタイズ済みクラスタ名 ([a-z0-9-], 63 文字以内)
    public var name: String

    /// vmnet サブネットベース (例: "192.168.100.0")
    public var subnet: String

    /// kubelet HTTPS ポート (10250〜10349 の範囲)
    public var kubeletPort: Int

    /// kubeconfig context 名 (= "kanata-<name>")
    public var contextName: String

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

    // MARK: - LoadBalancer VIP プール

    /// LoadBalancer Service に割り当てる VIP の先頭アドレスの末尾オクテット。
    ///
    /// VIP プールは podSubnet の `.loadBalancerVIPStart` 〜 `.loadBalancerVIPEnd`。
    /// デフォルトは `.200` 〜 `.250` (51 個)。
    ///
    /// 後方互換: このフィールドを持たない既存の cluster.json をデコードした場合、
    /// デフォルト値 200 が使われる。
    public var loadBalancerVIPStart: Int

    /// LoadBalancer Service に割り当てる VIP の末尾アドレスの末尾オクテット。
    ///
    /// 後方互換: このフィールドを持たない既存の cluster.json をデコードした場合、
    /// デフォルト値 250 が使われる。
    public var loadBalancerVIPEnd: Int

    // MARK: - マルチノード (ADR-0023 D-7)

    /// クラスタを構成するノードの配列。ADR-0023 D-7。
    ///
    /// 後方互換: `nodes` フィールドを持たない既存の cluster.json をデコードした場合、
    /// ホスト control-plane 1件 (name=name, role=.controlPlane, kubeletPort=kubeletPort) が
    /// 自動補完される。gatewayIP は ".<subnet>.5" のデフォルト値が使われる。
    public var nodes: [NodeDescriptor]

    public init(
        name: String,
        subnet: String,
        kubeletPort: Int,
        contextName: String,
        nodeLabel: String,
        stateDir: String,
        createdAt: Date,
        status: ClusterStatus,
        serviceCIDR: String = "10.96.0.0/12",
        clusterDomain: String = "cluster.local",
        clusterDNS: String = "10.96.0.10",
        loadBalancerVIPStart: Int = 200,
        loadBalancerVIPEnd: Int = 250,
        nodes: [NodeDescriptor]? = nil
    ) {
        self.name = name
        self.subnet = subnet
        self.kubeletPort = kubeletPort
        self.contextName = contextName
        self.nodeLabel = nodeLabel
        self.stateDir = stateDir
        self.createdAt = createdAt
        self.status = status
        self.serviceCIDR = serviceCIDR
        self.clusterDomain = clusterDomain
        self.clusterDNS = clusterDNS
        self.loadBalancerVIPStart = loadBalancerVIPStart
        self.loadBalancerVIPEnd = loadBalancerVIPEnd
        // nodes が未指定の場合はホスト control-plane 1件でデフォルト化
        self.nodes = nodes ?? [Self.defaultHostNode(name: name, subnet: subnet, kubeletPort: kubeletPort)]
    }

    // MARK: - デフォルトノード生成ヘルパー

    /// 後方互換用のホスト control-plane ノードデスクリプタを生成する。
    ///
    /// gatewayIP は ADR-0023 D-3 の ".5" (ホスト gateway の固定 IP)。
    public static func defaultHostNode(name: String, subnet: String, kubeletPort: Int) -> NodeDescriptor {
        // サブネット末尾の ".0" を ".5" に置換 (例: "192.168.100.0" → "192.168.100.5")
        let gatewayIP = Self.gatewayIP(subnet: subnet, offset: 5)
        return NodeDescriptor(
            name: name,
            role: .controlPlane,
            kubeletPort: kubeletPort,
            gatewayIP: gatewayIP
        )
    }

    /// サブネットベースアドレスの末尾オクテットをオフセット値に置き換えた IP アドレスを返す。
    ///
    /// - Parameters:
    ///   - subnet: "192.168.100.0" 形式のサブネットベース。
    ///   - offset: 末尾オクテットに設定する値。
    /// - Returns: 置換後の IP 文字列。フォーマットが不正な場合はそのまま subnet を返す。
    static func gatewayIP(subnet: String, offset: Int) -> String {
        var parts = subnet.split(separator: ".").map(String.init)
        guard parts.count == 4 else { return subnet }
        parts[3] = "\(offset)"
        return parts.joined(separator: ".")
    }

    // MARK: - APIServer proxy ポート (per-cluster, host-side)

    /// host-side APIServerProxy が bind する 127.0.0.1 のポート。
    /// admin kubeconfig の `server:` もこの値を指す。
    ///
    /// 複数クラスタを同時に動かすと全クラスタが 6443 を奪い合い、2 つめ以降が
    /// EADDRINUSE で proxy 不在 → kubeconfig(127.0.0.1:proxyPort)に到達できず
    /// readiness がタイムアウトする。これを避けるため per-cluster の kubeletPort(base)
    /// から決定的に導出して衝突をなくす。
    public var apiserverProxyPort: Int {
        Self.apiserverProxyPort(kubeletPortBase: kubeletPort)
    }

    /// kubeletPort base から APIServerProxy ポートを導出する(static 版)。
    /// ClusterDescriptor を組み立てる前(作成時など)でも使えるよう分離する。
    ///
    /// kubeletPort base は SubnetAllocator が 10250〜10349 で一意採番するので、
    /// `6443 + (base - 10250)` は 6443〜6542 の一意なポートになる。
    /// 最初のクラスタ(base=10250)は 6443 となり、既存 kubeconfig と後方互換。
    public static func apiserverProxyPort(kubeletPortBase: Int) -> Int {
        6443 + (kubeletPortBase - 10250)
    }
}

// MARK: - ClusterDescriptor: Codable

extension ClusterDescriptor: Codable {
    // CodingKeys を明示して自動合成 Codable を制御する。
    // `nodes` / `loadBalancerVIPStart` / `loadBalancerVIPEnd` は decodeIfPresent で読み、
    // 欠如時はデフォルト値で補完する(後方互換)。
    private enum CodingKeys: String, CodingKey {
        case name, subnet, kubeletPort, contextName, nodeLabel
        case stateDir, createdAt, status
        case serviceCIDR, clusterDomain, clusterDNS
        case loadBalancerVIPStart, loadBalancerVIPEnd
        case nodes
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        name        = try container.decode(String.self,        forKey: .name)
        subnet      = try container.decode(String.self,        forKey: .subnet)
        kubeletPort = try container.decode(Int.self,           forKey: .kubeletPort)
        contextName = try container.decode(String.self,        forKey: .contextName)
        nodeLabel   = try container.decode(String.self,        forKey: .nodeLabel)
        stateDir    = try container.decode(String.self,        forKey: .stateDir)
        createdAt   = try container.decode(Date.self,          forKey: .createdAt)
        status      = try container.decode(ClusterStatus.self, forKey: .status)
        serviceCIDR   = try container.decodeIfPresent(String.self, forKey: .serviceCIDR)   ?? "10.96.0.0/12"
        clusterDomain = try container.decodeIfPresent(String.self, forKey: .clusterDomain) ?? "cluster.local"
        clusterDNS    = try container.decodeIfPresent(String.self, forKey: .clusterDNS)    ?? "10.96.0.10"

        // 後方互換: LoadBalancer VIP レンジが無ければデフォルト値を補完
        loadBalancerVIPStart = try container.decodeIfPresent(Int.self, forKey: .loadBalancerVIPStart) ?? 200
        loadBalancerVIPEnd   = try container.decodeIfPresent(Int.self, forKey: .loadBalancerVIPEnd)   ?? 250

        // 後方互換: nodes が無ければホスト control-plane 1件を補完
        if let decoded = try container.decodeIfPresent([NodeDescriptor].self, forKey: .nodes) {
            nodes = decoded
        } else {
            nodes = [Self.defaultHostNode(name: name, subnet: subnet, kubeletPort: kubeletPort)]
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        try container.encode(name,                 forKey: .name)
        try container.encode(subnet,               forKey: .subnet)
        try container.encode(kubeletPort,          forKey: .kubeletPort)
        try container.encode(contextName,          forKey: .contextName)
        try container.encode(nodeLabel,            forKey: .nodeLabel)
        try container.encode(stateDir,             forKey: .stateDir)
        try container.encode(createdAt,            forKey: .createdAt)
        try container.encode(status,               forKey: .status)
        try container.encode(serviceCIDR,          forKey: .serviceCIDR)
        try container.encode(clusterDomain,        forKey: .clusterDomain)
        try container.encode(clusterDNS,           forKey: .clusterDNS)
        try container.encode(loadBalancerVIPStart, forKey: .loadBalancerVIPStart)
        try container.encode(loadBalancerVIPEnd,   forKey: .loadBalancerVIPEnd)
        try container.encode(nodes,                forKey: .nodes)
    }
}

public enum ClusterStatus: String, Codable, Sendable {
    case creating   // create cluster 実行中
    case running    // launchd 登録済み・プロセス稼働中
    case stopped    // launchd bootout 済み
    case deleting   // delete cluster 実行中
}
