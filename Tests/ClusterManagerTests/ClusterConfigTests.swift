// Tests/ClusterManagerTests/ClusterConfigTests.swift

import Testing
import Foundation
import Logging
@testable import ClusterManager

// MARK: - ClusterConfigParser テスト

@Suite("ClusterConfigParser")
struct ClusterConfigParserTests {

    private var parser: ClusterConfigParser {
        ClusterConfigParser(logger: Logger(label: "test"))
    }

    // MARK: 正常系

    @Test("control-plane + worker×2 の YAML を正しくパースする")
    func parseThreeNodeCluster() throws {
        let yaml = """
        kind: Cluster
        apiVersion: kind.x-k8s.io/v1alpha4
        nodes:
          - role: control-plane
          - role: worker
          - role: worker
        """
        let config = try parser.parse(yaml)
        #expect(config.hasControlPlane == true)
        #expect(config.workerCount == 2)
    }

    @Test("worker のみ (control-plane なし) をパースできる")
    func parseWorkerOnly() throws {
        let yaml = """
        kind: Cluster
        nodes:
          - role: worker
        """
        let config = try parser.parse(yaml)
        #expect(config.hasControlPlane == false)
        #expect(config.workerCount == 1)
    }

    @Test("control-plane のみ (worker なし) をパースできる")
    func parseControlPlaneOnly() throws {
        let yaml = """
        kind: Cluster
        nodes:
          - role: control-plane
        """
        let config = try parser.parse(yaml)
        #expect(config.hasControlPlane == true)
        #expect(config.workerCount == 0)
    }

    @Test("nodes なしの YAML は hasControlPlane=false, workerCount=0 を返す")
    func parseNoNodes() throws {
        let yaml = """
        kind: Cluster
        """
        let config = try parser.parse(yaml)
        #expect(config.hasControlPlane == false)
        #expect(config.workerCount == 0)
    }

    @Test("複数 control-plane があっても hasControlPlane=true・1件とみなす")
    func parseMultipleControlPlane() throws {
        let yaml = """
        kind: Cluster
        nodes:
          - role: control-plane
          - role: control-plane
        """
        // ADR-0023 D-1: 複数あっても hasControlPlane=true のまま(エラーにしない)
        let config = try parser.parse(yaml)
        #expect(config.hasControlPlane == true)
        #expect(config.workerCount == 0)
    }

    // MARK: 未知キー無視

    @Test("未知のトップレベルキーは無視してパースできる")
    func ignoreUnknownTopLevelKeys() throws {
        let yaml = """
        kind: Cluster
        apiVersion: kind.x-k8s.io/v1alpha4
        name: dev
        networking:
          podSubnet: "10.244.0.0/16"
        nodes:
          - role: worker
        """
        let config = try parser.parse(yaml)
        #expect(config.workerCount == 1)
    }

    @Test("nodes[] の未知キーは無視してパースできる")
    func ignoreUnknownNodeKeys() throws {
        let yaml = """
        kind: Cluster
        nodes:
          - role: worker
            labels:
              tier: backend
            extraMounts:
              - hostPath: /tmp
                containerPath: /tmp
            extraPortMappings:
              - containerPort: 80
                hostPort: 8080
            kubeadmConfigPatches:
              - |
                apiVersion: kubeadm.k8s.io/v1beta3
        """
        let config = try parser.parse(yaml)
        #expect(config.workerCount == 1)
    }

    @Test("apiVersion 違いでもエラーにならない")
    func parseAnyApiVersion() throws {
        let yaml = """
        kind: Cluster
        apiVersion: kind.x-k8s.io/v1alpha3
        nodes:
          - role: worker
        """
        let config = try parser.parse(yaml)
        #expect(config.workerCount == 1)
    }

    @Test("kind キーなしでも警告だけでパースできる")
    func parseNoKindKey() throws {
        let yaml = """
        nodes:
          - role: worker
        """
        let config = try parser.parse(yaml)
        #expect(config.workerCount == 1)
    }

    // MARK: エラー系

    @Test("kind が Cluster 以外は unexpectedKind を throw する")
    func parseUnexpectedKind() throws {
        let yaml = """
        kind: KubeadmCluster
        nodes:
          - role: worker
        """
        #expect(throws: ClusterConfigError.unexpectedKind("KubeadmCluster")) {
            try parser.parse(yaml)
        }
    }

    @Test("nodes[].role が未知の値は unknownRole を throw する")
    func parseUnknownRole() throws {
        let yaml = """
        kind: Cluster
        nodes:
          - role: etcd
        """
        #expect(throws: ClusterConfigError.unknownRole("etcd", index: 0)) {
            try parser.parse(yaml)
        }
    }

    @Test("nodes[].role が欠如した場合は missingRole を throw する")
    func parseMissingRole() throws {
        let yaml = """
        kind: Cluster
        nodes:
          - labels:
              tier: backend
        """
        #expect(throws: ClusterConfigError.missingRole(index: 0)) {
            try parser.parse(yaml)
        }
    }

    @Test("2番目の node で unknownRole のとき index=1 が入る")
    func parseUnknownRoleSecondNode() throws {
        let yaml = """
        kind: Cluster
        nodes:
          - role: worker
          - role: load-balancer
        """
        #expect(throws: ClusterConfigError.unknownRole("load-balancer", index: 1)) {
            try parser.parse(yaml)
        }
    }

    @Test("YAML パースエラーは parseFailure を throw する")
    func parseInvalidYaml() throws {
        let yaml = "{ invalid: yaml: ["
        do {
            _ = try parser.parse(yaml)
            Issue.record("expected ClusterConfigError.parseFailure to be thrown")
        } catch ClusterConfigError.parseFailure {
            // 期待通り
        } catch {
            Issue.record("expected parseFailure, got \(error)")
        }
    }
}

// MARK: - KubeletPortAllocator.allocateBand テスト

@Suite("KubeletPortAllocator.allocateBand")
struct KubeletPortAllocatorBandTests {

    // MARK: 正常系

    @Test("既存クラスタなし・count=1 → 10250 を返す")
    func allocateBandFromEmpty() throws {
        let base = try KubeletPortAllocator.allocateBand(
            usedPorts: [],
            count: 1,
            isAvailable: { _ in true }
        )
        #expect(base == 10250)
    }

    @Test("既存クラスタなし・count=3 → 10250 を返す")
    func allocateBandCount3FromEmpty() throws {
        let base = try KubeletPortAllocator.allocateBand(
            usedPorts: [],
            count: 3,
            isAvailable: { _ in true }
        )
        #expect(base == 10250)
    }

    @Test("base=10250 count=1 が占有 → count=1 の割当は 10251 を返す")
    func allocateBandSkipsExisting() throws {
        let base = try KubeletPortAllocator.allocateBand(
            usedPorts: [10250],
            usedNodeCounts: [10250: 1],
            count: 1,
            isAvailable: { _ in true }
        )
        #expect(base == 10251)
    }

    @Test("base=10250 count=3 が占有 → count=1 の割当は 10253 を返す")
    func allocateBandSkipsExistingBand() throws {
        // [10250, 10252] が占有 → 次の空き 1-band は 10253
        let base = try KubeletPortAllocator.allocateBand(
            usedPorts: [10250],
            usedNodeCounts: [10250: 3],
            count: 1,
            isAvailable: { _ in true }
        )
        #expect(base == 10253)
    }

    @Test("base=10250 count=2, base=10253 count=2 が占有 → count=2 の割当は 10255 を返す")
    func allocateBandMultipleExisting() throws {
        // [10250,10251] と [10253,10254] が占有 → count=2 帯の最小空き base は 10255
        let base = try KubeletPortAllocator.allocateBand(
            usedPorts: [10250, 10253],
            usedNodeCounts: [10250: 2, 10253: 2],
            count: 2,
            isAvailable: { _ in true }
        )
        #expect(base == 10255)
    }

    @Test("usedNodeCounts が省略されると全クラスタを count=1 とみなす")
    func allocateBandDefaultNodeCount() throws {
        // usedNodeCounts 省略 → 10250 が count=1 占有 → 次は 10251
        let base = try KubeletPortAllocator.allocateBand(
            usedPorts: [10250],
            count: 1,
            isAvailable: { _ in true }
        )
        #expect(base == 10251)
    }

    @Test("OS 占有ポートを帯内に含む候補はスキップされる")
    func allocateBandSkipsOSBusy() throws {
        // 10250 が OS 占有 → count=1 の割当は 10251
        let base = try KubeletPortAllocator.allocateBand(
            usedPorts: [],
            count: 1,
            isAvailable: { port in port != 10250 }
        )
        #expect(base == 10251)
    }

    @Test("count=2 の帯で一部ポートが OS 占有ならスキップされる")
    func allocateBandSkipsPartialOSBusy() throws {
        // 10250 は空き・10251 は OS 占有 → [10250,10251] は使えない → 次は 10252
        let base = try KubeletPortAllocator.allocateBand(
            usedPorts: [],
            count: 2,
            isAvailable: { port in port != 10251 }
        )
        #expect(base == 10252)
    }

    // MARK: エラー系

    @Test("count=1 で全ポート使用中 → PortExhaustedError を throw する")
    func allocateBandExhausted() throws {
        let used = Set(10250...10349)
        #expect(throws: PortExhaustedError.self) {
            try KubeletPortAllocator.allocateBand(
                usedPorts: used,
                usedNodeCounts: Dictionary(uniqueKeysWithValues: (10250...10349).map { ($0, 1) }),
                count: 1,
                isAvailable: { _ in true }
            )
        }
    }

    @Test("count=100 は [10250,10349] ちょうど → 10250 を返す")
    func allocateBandFullRange() throws {
        let base = try KubeletPortAllocator.allocateBand(
            usedPorts: [],
            count: 100,
            isAvailable: { _ in true }
        )
        #expect(base == 10250)
    }

    @Test("count=51 で base=10250 count=50 が占有 → 残り 50 に収まらず PortExhaustedError")
    func allocateBandNoRoomForLargeBand() throws {
        // [10250,10299] が占有、残りは [10300,10349] = 50 ポート → count=51 は入らない
        #expect(throws: PortExhaustedError.self) {
            try KubeletPortAllocator.allocateBand(
                usedPorts: [10250],
                usedNodeCounts: [10250: 50],
                count: 51,
                isAvailable: { _ in true }
            )
        }
    }
}

// MARK: - ClusterDescriptor nodes 後方互換デコードテスト

@Suite("ClusterDescriptor.nodes 後方互換")
struct ClusterDescriptorNodesTests {

    private let iso8601: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt
    }()

    private var baseJSON: String {
        """
        {
          "name": "dev",
          "subnet": "192.168.100.0",
          "kubeletPort": 10250,
          "contextName": "kanata-dev",
          "nodeLabel": "io.kanata.kanata.dev",
          "stateDir": "/tmp/clusters/dev",
          "createdAt": "2026-06-20T00:00:00.000Z",
          "status": "running",
          "serviceCIDR": "10.96.0.0/12",
          "clusterDomain": "cluster.local",
          "clusterDNS": "10.96.0.10"
        }
        """
    }

    @Test("nodes フィールドなし → ホスト control-plane 1件が補完される")
    func decodeNoNodesField() throws {
        let data = Data(baseJSON.utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let descriptor = try decoder.decode(ClusterDescriptor.self, from: data)

        #expect(descriptor.nodes.count == 1)
        let node = descriptor.nodes[0]
        #expect(node.name == "dev")
        #expect(node.role == .controlPlane)
        #expect(node.kubeletPort == 10250)
        #expect(node.gatewayIP == "192.168.100.5")
    }

    @Test("nodes フィールドあり → そのまま使われる")
    func decodeWithNodesField() throws {
        let json = """
        {
          "name": "dev",
          "subnet": "192.168.100.0",
          "kubeletPort": 10250,
          "contextName": "kanata-dev",
          "nodeLabel": "io.kanata.kanata.dev",
          "stateDir": "/tmp/clusters/dev",
          "createdAt": "2026-06-20T00:00:00.000Z",
          "status": "running",
          "serviceCIDR": "10.96.0.0/12",
          "clusterDomain": "cluster.local",
          "clusterDNS": "10.96.0.10",
          "nodes": [
            {"name": "dev-host", "role": "controlPlane", "kubeletPort": 10250, "gatewayIP": "192.168.100.5"},
            {"name": "dev-worker", "role": "worker",       "kubeletPort": 10251, "gatewayIP": "192.168.100.6"},
            {"name": "dev-worker2","role": "worker",       "kubeletPort": 10252, "gatewayIP": "192.168.100.7"}
          ]
        }
        """
        let data = Data(json.utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let descriptor = try decoder.decode(ClusterDescriptor.self, from: data)

        #expect(descriptor.nodes.count == 3)
        #expect(descriptor.nodes[0].role == .controlPlane)
        #expect(descriptor.nodes[1].name == "dev-worker")
        #expect(descriptor.nodes[1].kubeletPort == 10251)
        #expect(descriptor.nodes[2].gatewayIP == "192.168.100.7")
    }

    @Test("エンコード→デコードのラウンドトリップで nodes が保持される")
    func roundTripWithNodes() throws {
        let paths = try ClusterPaths(name: "rt", home: "/tmp")
        let nodes: [NodeDescriptor] = [
            NodeDescriptor(name: "rt-host",    role: .controlPlane, kubeletPort: 10250, gatewayIP: "192.168.101.5"),
            NodeDescriptor(name: "rt-worker",  role: .worker,        kubeletPort: 10251, gatewayIP: "192.168.101.6"),
        ]
        let original = ClusterDescriptor(
            name: "rt",
            subnet: "192.168.101.0",
            kubeletPort: 10250,
            contextName: paths.contextName,
            nodeLabel: paths.nodeLabel,
            stateDir: paths.stateDir,
            createdAt: Date(timeIntervalSince1970: 0),
            status: .running,
            nodes: nodes
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let encoded = try encoder.encode(original)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ClusterDescriptor.self, from: encoded)

        #expect(decoded.nodes.count == 2)
        #expect(decoded.nodes[0].name == "rt-host")
        #expect(decoded.nodes[0].role == .controlPlane)
        #expect(decoded.nodes[1].name == "rt-worker")
        #expect(decoded.nodes[1].role == .worker)
        #expect(decoded.nodes[1].gatewayIP == "192.168.101.6")
    }

    @Test("init(nodes:nil) → defaultHostNode が nodes に設定される")
    func initNodesNil() throws {
        let descriptor = ClusterDescriptor(
            name: "x",
            subnet: "192.168.102.0",
            kubeletPort: 10260,
            contextName: "kanata-x",
            nodeLabel: "io.kanata.kanata.x",
            stateDir: "/tmp/x",
            createdAt: Date(timeIntervalSince1970: 0),
            status: .creating,
            nodes: nil
        )
        #expect(descriptor.nodes.count == 1)
        #expect(descriptor.nodes[0].role == .controlPlane)
        #expect(descriptor.nodes[0].kubeletPort == 10260)
        #expect(descriptor.nodes[0].gatewayIP == "192.168.102.5")
    }

    @Test("defaultHostNode の gatewayIP は subnet の末尾を .5 に置換したもの")
    func defaultHostNodeGatewayIP() {
        let node = ClusterDescriptor.defaultHostNode(
            name: "g",
            subnet: "192.168.199.0",
            kubeletPort: 10349
        )
        #expect(node.gatewayIP == "192.168.199.5")
        #expect(node.role == .controlPlane)
        #expect(node.kubeletPort == 10349)
    }
}
