// Tests/ClusterManagerTests/IngressFoundationTests.swift
//
// F1 Foundation テスト。
// - ExtraPortMapping YAML パース (control-plane + worker 両方に mapping があるケース / 無いケース)
// - ClusterDescriptor 後方互換デコード (新フィールドなし旧 JSON → デフォルト値)
// - VIP レンジ導出の正しさ

import Testing
import Foundation
import Logging
@testable import ClusterManager

// MARK: - ExtraPortMapping パーステスト

@Suite("ClusterConfig: extraPortMappings パース")
struct ClusterConfigExtraPortMappingsTests {

    private var parser: ClusterConfigParser {
        ClusterConfigParser(logger: Logger(label: "test"))
    }

    // MARK: 正常系: mapping あり

    @Test("control-plane のみに extraPortMappings がある場合")
    func parseControlPlaneMappings() throws {
        let yaml = """
        kind: Cluster
        nodes:
          - role: control-plane
            extraPortMappings:
              - containerPort: 80
                hostPort: 8080
              - containerPort: 443
                hostPort: 8443
                protocol: TCP
                listenAddress: 0.0.0.0
        """
        let config = try parser.parse(yaml)
        #expect(config.hasControlPlane == true)
        #expect(config.workerCount == 0)

        // control-plane のマッピング
        #expect(config.nodePortMappings.count == 1)
        let cpMappings = config.nodePortMappings[0]
        #expect(cpMappings.count == 2)

        let first = cpMappings[0]
        #expect(first.containerPort == 80)
        #expect(first.hostPort == 8080)
        #expect(first.protocol == "TCP")              // デフォルト
        #expect(first.listenAddress == "127.0.0.1")   // デフォルト

        let second = cpMappings[1]
        #expect(second.containerPort == 443)
        #expect(second.hostPort == 8443)
        #expect(second.protocol == "TCP")
        #expect(second.listenAddress == "0.0.0.0")
    }

    @Test("worker のみに extraPortMappings がある場合")
    func parseWorkerMappings() throws {
        let yaml = """
        kind: Cluster
        nodes:
          - role: worker
            extraPortMappings:
              - containerPort: 30080
                hostPort: 30080
                protocol: UDP
        """
        let config = try parser.parse(yaml)
        #expect(config.workerCount == 1)
        #expect(config.nodePortMappings.count == 1)

        let workerMappings = config.nodePortMappings[0]
        #expect(workerMappings.count == 1)
        #expect(workerMappings[0].containerPort == 30080)
        #expect(workerMappings[0].hostPort == 30080)
        #expect(workerMappings[0].protocol == "UDP")
        #expect(workerMappings[0].listenAddress == "127.0.0.1")  // デフォルト
    }

    @Test("control-plane と worker の両方に extraPortMappings がある場合")
    func parseBothRolesMappings() throws {
        let yaml = """
        kind: Cluster
        nodes:
          - role: control-plane
            extraPortMappings:
              - containerPort: 80
                hostPort: 8080
          - role: worker
            extraPortMappings:
              - containerPort: 3000
                hostPort: 3000
              - containerPort: 3001
                hostPort: 3001
                listenAddress: 0.0.0.0
        """
        let config = try parser.parse(yaml)
        #expect(config.hasControlPlane == true)
        #expect(config.workerCount == 1)
        #expect(config.nodePortMappings.count == 2)

        // control-plane (index=0)
        let cpMappings = config.nodePortMappings[0]
        #expect(cpMappings.count == 1)
        #expect(cpMappings[0].containerPort == 80)
        #expect(cpMappings[0].hostPort == 8080)

        // worker (index=1)
        let workerMappings = config.nodePortMappings[1]
        #expect(workerMappings.count == 2)
        #expect(workerMappings[0].containerPort == 3000)
        #expect(workerMappings[1].containerPort == 3001)
        #expect(workerMappings[1].listenAddress == "0.0.0.0")
    }

    // MARK: 正常系: mapping なし

    @Test("extraPortMappings が省略されたノードは空配列になる")
    func parseNoMappings() throws {
        let yaml = """
        kind: Cluster
        nodes:
          - role: control-plane
          - role: worker
        """
        let config = try parser.parse(yaml)
        #expect(config.nodePortMappings.count == 2)
        #expect(config.nodePortMappings[0].isEmpty)
        #expect(config.nodePortMappings[1].isEmpty)
    }

    @Test("nodes なしのとき nodePortMappings は空配列")
    func parseNoNodes() throws {
        let yaml = """
        kind: Cluster
        """
        let config = try parser.parse(yaml)
        #expect(config.nodePortMappings.isEmpty)
    }

    @Test("一方のノードだけ mapping あり、もう一方なし")
    func parsePartialMappings() throws {
        let yaml = """
        kind: Cluster
        nodes:
          - role: control-plane
          - role: worker
            extraPortMappings:
              - containerPort: 8080
                hostPort: 8080
        """
        let config = try parser.parse(yaml)
        #expect(config.nodePortMappings.count == 2)
        #expect(config.nodePortMappings[0].isEmpty)          // control-plane: なし
        #expect(config.nodePortMappings[1].count == 1)       // worker: あり
        #expect(config.nodePortMappings[1][0].containerPort == 8080)
    }

    @Test("複数 worker それぞれに mapping がある場合")
    func parseMultipleWorkersMappings() throws {
        let yaml = """
        kind: Cluster
        nodes:
          - role: control-plane
          - role: worker
            extraPortMappings:
              - containerPort: 80
                hostPort: 8080
          - role: worker
            extraPortMappings:
              - containerPort: 443
                hostPort: 8443
        """
        let config = try parser.parse(yaml)
        #expect(config.workerCount == 2)
        #expect(config.nodePortMappings.count == 3)
        #expect(config.nodePortMappings[0].isEmpty)
        #expect(config.nodePortMappings[1][0].hostPort == 8080)
        #expect(config.nodePortMappings[2][0].hostPort == 8443)
    }

    // MARK: デフォルト値

    @Test("protocol を省略すると TCP になる")
    func parseDefaultProtocol() throws {
        let yaml = """
        kind: Cluster
        nodes:
          - role: worker
            extraPortMappings:
              - containerPort: 80
                hostPort: 8080
        """
        let config = try parser.parse(yaml)
        #expect(config.nodePortMappings[0][0].protocol == "TCP")
    }

    @Test("listenAddress を省略すると 127.0.0.1 になる")
    func parseDefaultListenAddress() throws {
        let yaml = """
        kind: Cluster
        nodes:
          - role: worker
            extraPortMappings:
              - containerPort: 80
                hostPort: 8080
        """
        let config = try parser.parse(yaml)
        #expect(config.nodePortMappings[0][0].listenAddress == "127.0.0.1")
    }
}

// MARK: - ClusterDescriptor 後方互換デコードテスト

@Suite("ClusterDescriptor 後方互換デコード (新フィールド)")
struct ClusterDescriptorBackwardCompatTests {

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// loadBalancerVIPStart/End と nodes[].extraPortMappings を持たない旧 JSON
    private var legacyJSON: String {
        """
        {
          "name": "legacy",
          "subnet": "192.168.100.0",
          "kubeletPort": 10250,
          "contextName": "kanata-legacy",
          "nodeLabel": "io.kanata.kanata.legacy",
          "stateDir": "/tmp/clusters/legacy",
          "createdAt": "2026-01-01T00:00:00.000Z",
          "status": "running",
          "serviceCIDR": "10.96.0.0/12",
          "clusterDomain": "cluster.local",
          "clusterDNS": "10.96.0.10",
          "nodes": [
            {"name": "legacy-host", "role": "controlPlane", "kubeletPort": 10250, "gatewayIP": "192.168.100.5"}
          ]
        }
        """
    }

    @Test("旧 JSON (loadBalancerVIPStart/End なし) → デフォルト値 200/250 で補完")
    func decodeLegacyVIPRange() throws {
        let data = Data(legacyJSON.utf8)
        let descriptor = try decoder.decode(ClusterDescriptor.self, from: data)
        #expect(descriptor.loadBalancerVIPStart == 200)
        #expect(descriptor.loadBalancerVIPEnd == 250)
    }

    @Test("旧 JSON (nodes[].extraPortMappings なし) → 空配列で補完")
    func decodeLegacyNodeExtraPortMappings() throws {
        let data = Data(legacyJSON.utf8)
        let descriptor = try decoder.decode(ClusterDescriptor.self, from: data)
        #expect(descriptor.nodes.count == 1)
        #expect(descriptor.nodes[0].extraPortMappings.isEmpty)
    }

    @Test("旧 JSON (nodes フィールド自体なし) → デフォルト補完 + 全フィールドのデフォルト値")
    func decodeLegacyNoNodesField() throws {
        let json = """
        {
          "name": "old",
          "subnet": "192.168.101.0",
          "kubeletPort": 10251,
          "contextName": "kanata-old",
          "nodeLabel": "io.kanata.kanata.old",
          "stateDir": "/tmp/clusters/old",
          "createdAt": "2026-01-01T00:00:00.000Z",
          "status": "running",
          "serviceCIDR": "10.96.0.0/12",
          "clusterDomain": "cluster.local",
          "clusterDNS": "10.96.0.10"
        }
        """
        let data = Data(json.utf8)
        let descriptor = try decoder.decode(ClusterDescriptor.self, from: data)
        // nodes 後方互換
        #expect(descriptor.nodes.count == 1)
        #expect(descriptor.nodes[0].role == .controlPlane)
        // 新フィールドのデフォルト
        #expect(descriptor.loadBalancerVIPStart == 200)
        #expect(descriptor.loadBalancerVIPEnd == 250)
        #expect(descriptor.nodes[0].extraPortMappings.isEmpty)
    }

    @Test("新フィールドを含む JSON のラウンドトリップ")
    func roundTripWithNewFields() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        let original = ClusterDescriptor(
            name: "rt2",
            subnet: "192.168.200.0",
            kubeletPort: 10260,
            contextName: "kanata-rt2",
            nodeLabel: "io.kanata.kanata.rt2",
            stateDir: "/tmp/rt2",
            createdAt: Date(timeIntervalSince1970: 0),
            status: .running,
            loadBalancerVIPStart: 200,
            loadBalancerVIPEnd: 250,
            nodes: [
                NodeDescriptor(
                    name: "rt2-host",
                    role: .controlPlane,
                    kubeletPort: 10260,
                    gatewayIP: "192.168.200.5",
                    extraPortMappings: [
                        ExtraPortMapping(containerPort: 80, hostPort: 8080),
                        ExtraPortMapping(containerPort: 443, hostPort: 8443, protocol: "TCP", listenAddress: "0.0.0.0"),
                    ]
                ),
            ]
        )

        let encoded = try encoder.encode(original)
        let decoded = try decoder.decode(ClusterDescriptor.self, from: encoded)

        #expect(decoded.loadBalancerVIPStart == 200)
        #expect(decoded.loadBalancerVIPEnd == 250)
        #expect(decoded.nodes[0].extraPortMappings.count == 2)
        #expect(decoded.nodes[0].extraPortMappings[0].containerPort == 80)
        #expect(decoded.nodes[0].extraPortMappings[1].listenAddress == "0.0.0.0")
    }
}

// MARK: - VIP レンジ導出テスト

@Suite("ClusterPaths: VIP レンジ導出")
struct ClusterPathsVIPTests {

    // MARK: loadBalancerVIPs

    @Test("デフォルト (start=200, end=250) で 51 件の VIP リスト")
    func vipDefaultRange() {
        let vips = ClusterPaths.loadBalancerVIPs(subnet: "192.168.100.0")
        #expect(vips.count == 51)
        #expect(vips.first == "192.168.100.200")
        #expect(vips.last == "192.168.100.250")
    }

    @Test("VIP リストの全要素が正しい IP 形式")
    func vipListAllCorrect() {
        let vips = ClusterPaths.loadBalancerVIPs(subnet: "192.168.200.0")
        for (i, vip) in vips.enumerated() {
            #expect(vip == "192.168.200.\(200 + i)")
        }
    }

    @Test("start > end のとき空配列")
    func vipEmptyWhenStartGreaterThanEnd() {
        let vips = ClusterPaths.loadBalancerVIPs(subnet: "192.168.100.0", start: 250, end: 200)
        #expect(vips.isEmpty)
    }

    @Test("start == end のとき 1 件")
    func vipSingleElement() {
        let vips = ClusterPaths.loadBalancerVIPs(subnet: "10.0.0.0", start: 200, end: 200)
        #expect(vips.count == 1)
        #expect(vips[0] == "10.0.0.200")
    }

    @Test("任意の subnet で正しい第三オクテットが使われる")
    func vipSubnetVariants() {
        let vips100 = ClusterPaths.loadBalancerVIPs(subnet: "192.168.100.0")
        let vips101 = ClusterPaths.loadBalancerVIPs(subnet: "192.168.101.0")
        #expect(vips100[0] == "192.168.100.200")
        #expect(vips101[0] == "192.168.101.200")
    }

    @Test("不正な subnet フォーマット → 空配列")
    func vipInvalidSubnet() {
        let vips = ClusterPaths.loadBalancerVIPs(subnet: "invalid")
        #expect(vips.isEmpty)
    }

    // MARK: loadBalancerVIP (index 指定)

    @Test("index=0 → start と同じ IP")
    func vipIndexZero() {
        let vip = ClusterPaths.loadBalancerVIP(subnet: "192.168.100.0", index: 0)
        #expect(vip == "192.168.100.200")
    }

    @Test("index=50 → end と同じ IP (200+50=250)")
    func vipIndexLast() {
        let vip = ClusterPaths.loadBalancerVIP(subnet: "192.168.100.0", index: 50)
        #expect(vip == "192.168.100.250")
    }

    @Test("index=51 → range 外なので nil")
    func vipIndexOutOfRange() {
        let vip = ClusterPaths.loadBalancerVIP(subnet: "192.168.100.0", index: 51)
        #expect(vip == nil)
    }

    @Test("カスタム start/end で正しく導出される")
    func vipCustomRange() {
        let vip = ClusterPaths.loadBalancerVIP(subnet: "10.0.0.0", index: 0, start: 210, end: 220)
        #expect(vip == "10.0.0.210")
    }

    @Test("カスタム start/end の境界値")
    func vipCustomRangeBoundary() {
        let vip = ClusterPaths.loadBalancerVIP(subnet: "10.0.0.0", index: 10, start: 210, end: 220)
        #expect(vip == "10.0.0.220")
    }

    @Test("カスタム start/end 超えると nil")
    func vipCustomRangeExceeded() {
        let vip = ClusterPaths.loadBalancerVIP(subnet: "10.0.0.0", index: 11, start: 210, end: 220)
        #expect(vip == nil)
    }

    @Test("不正な subnet フォーマット → nil")
    func vipIndexInvalidSubnet() {
        let vip = ClusterPaths.loadBalancerVIP(subnet: "bad", index: 0)
        #expect(vip == nil)
    }
}

// MARK: - ExtraPortMapping 型テスト

@Suite("ExtraPortMapping")
struct ExtraPortMappingTests {

    @Test("デフォルト値が正しい")
    func defaults() {
        let m = ExtraPortMapping(containerPort: 80, hostPort: 8080)
        #expect(m.containerPort == 80)
        #expect(m.hostPort == 8080)
        #expect(m.protocol == "TCP")
        #expect(m.listenAddress == "127.0.0.1")
    }

    @Test("すべてのフィールドを指定して初期化できる")
    func allFields() {
        let m = ExtraPortMapping(
            containerPort: 53,
            hostPort: 5300,
            protocol: "UDP",
            listenAddress: "0.0.0.0"
        )
        #expect(m.containerPort == 53)
        #expect(m.hostPort == 5300)
        #expect(m.protocol == "UDP")
        #expect(m.listenAddress == "0.0.0.0")
    }

    @Test("Equatable: 同じ値は等しい")
    func equatable() {
        let a = ExtraPortMapping(containerPort: 80, hostPort: 8080)
        let b = ExtraPortMapping(containerPort: 80, hostPort: 8080)
        #expect(a == b)
    }

    @Test("Equatable: 異なるフィールドは等しくない")
    func equatableNotEqual() {
        let a = ExtraPortMapping(containerPort: 80, hostPort: 8080)
        let b = ExtraPortMapping(containerPort: 80, hostPort: 9090)
        #expect(a != b)
    }

    @Test("Codable ラウンドトリップ")
    func codableRoundTrip() throws {
        let original = ExtraPortMapping(
            containerPort: 443,
            hostPort: 8443,
            protocol: "TCP",
            listenAddress: "0.0.0.0"
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ExtraPortMapping.self, from: data)
        #expect(original == decoded)
    }
}
