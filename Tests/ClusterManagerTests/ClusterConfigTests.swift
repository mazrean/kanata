// Tests/ClusterManagerTests/ClusterConfigTests.swift

import Foundation
import Logging
import Testing

@testable import ClusterManager

// MARK: - ClusterConfigParser Tests

@Suite("ClusterConfigParser")
struct ClusterConfigParserTests {

    private var parser: ClusterConfigParser {
        ClusterConfigParser(logger: Logger(label: "test"))
    }

    // MARK: Happy path

    @Test("correctly parses YAML with control-plane + 2 workers")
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

    @Test("can parse worker-only (no control-plane)")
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

    @Test("can parse control-plane-only (no workers)")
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

    @Test("YAML without nodes returns hasControlPlane=false, workerCount=0")
    func parseNoNodes() throws {
        let yaml = """
            kind: Cluster
            """
        let config = try parser.parse(yaml)
        #expect(config.hasControlPlane == false)
        #expect(config.workerCount == 0)
    }

    @Test("multiple control-planes still yield hasControlPlane=true, treated as one")
    func parseMultipleControlPlane() throws {
        let yaml = """
            kind: Cluster
            nodes:
              - role: control-plane
              - role: control-plane
            """
        // ADR-0023 D-1: even with multiple, hasControlPlane remains true (not an error)
        let config = try parser.parse(yaml)
        #expect(config.hasControlPlane == true)
        #expect(config.workerCount == 0)
    }

    // MARK: Unknown key tolerance

    @Test("unknown top-level keys are ignored and parsing succeeds")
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

    @Test("unknown keys inside nodes[] are ignored and parsing succeeds")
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

    @Test("no error for different apiVersion")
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

    @Test("can parse with only a warning when kind key is absent")
    func parseNoKindKey() throws {
        let yaml = """
            nodes:
              - role: worker
            """
        let config = try parser.parse(yaml)
        #expect(config.workerCount == 1)
    }

    // MARK: Error cases

    @Test("throws unexpectedKind when kind is not Cluster")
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

    @Test("throws unknownRole when nodes[].role has an unknown value")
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

    @Test("throws missingRole when nodes[].role is absent")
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

    @Test("unknownRole on the second node carries index=1")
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

    @Test("YAML parse error throws parseFailure")
    func parseInvalidYaml() throws {
        let yaml = "{ invalid: yaml: ["
        do {
            _ = try parser.parse(yaml)
            Issue.record("expected ClusterConfigError.parseFailure to be thrown")
        } catch ClusterConfigError.parseFailure {
            // expected
        } catch {
            Issue.record("expected parseFailure, got \(error)")
        }
    }
}

// MARK: - KubeletPortAllocator.allocateBand Tests

@Suite("KubeletPortAllocator.allocateBand")
struct KubeletPortAllocatorBandTests {

    // MARK: Happy path

    @Test("no existing clusters, count=1 → returns 10250")
    func allocateBandFromEmpty() throws {
        let base = try KubeletPortAllocator.allocateBand(
            usedPorts: [],
            count: 1,
            isAvailable: { _ in true }
        )
        #expect(base == 10250)
    }

    @Test("no existing clusters, count=3 → returns 10250")
    func allocateBandCount3FromEmpty() throws {
        let base = try KubeletPortAllocator.allocateBand(
            usedPorts: [],
            count: 3,
            isAvailable: { _ in true }
        )
        #expect(base == 10250)
    }

    @Test("base=10250 count=1 is occupied → count=1 allocation returns 10251")
    func allocateBandSkipsExisting() throws {
        let base = try KubeletPortAllocator.allocateBand(
            usedPorts: [10250],
            usedNodeCounts: [10250: 1],
            count: 1,
            isAvailable: { _ in true }
        )
        #expect(base == 10251)
    }

    @Test("base=10250 count=3 is occupied → count=1 allocation returns 10253")
    func allocateBandSkipsExistingBand() throws {
        // [10250, 10252] are occupied → next free 1-band is 10253
        let base = try KubeletPortAllocator.allocateBand(
            usedPorts: [10250],
            usedNodeCounts: [10250: 3],
            count: 1,
            isAvailable: { _ in true }
        )
        #expect(base == 10253)
    }

    @Test("base=10250 count=2 and base=10253 count=2 are occupied → count=2 allocation returns 10255")
    func allocateBandMultipleExisting() throws {
        // [10250,10251] and [10253,10254] are occupied → smallest free base for count=2 band is 10255
        let base = try KubeletPortAllocator.allocateBand(
            usedPorts: [10250, 10253],
            usedNodeCounts: [10250: 2, 10253: 2],
            count: 2,
            isAvailable: { _ in true }
        )
        #expect(base == 10255)
    }

    @Test("omitting usedNodeCounts treats all clusters as count=1")
    func allocateBandDefaultNodeCount() throws {
        // usedNodeCounts omitted → 10250 occupied with count=1 → next is 10251
        let base = try KubeletPortAllocator.allocateBand(
            usedPorts: [10250],
            count: 1,
            isAvailable: { _ in true }
        )
        #expect(base == 10251)
    }

    @Test("candidates containing an OS-occupied port within the band are skipped")
    func allocateBandSkipsOSBusy() throws {
        // 10250 is OS-occupied → count=1 allocation returns 10251
        let base = try KubeletPortAllocator.allocateBand(
            usedPorts: [],
            count: 1,
            isAvailable: { port in port != 10250 }
        )
        #expect(base == 10251)
    }

    @Test("band is skipped if any port within a count=2 band is OS-occupied")
    func allocateBandSkipsPartialOSBusy() throws {
        // 10250 is free; 10251 is OS-occupied → [10250,10251] cannot be used → next is 10252
        let base = try KubeletPortAllocator.allocateBand(
            usedPorts: [],
            count: 2,
            isAvailable: { port in port != 10251 }
        )
        #expect(base == 10252)
    }

    // MARK: Error cases

    @Test("all ports in use with count=1 → throws PortExhaustedError")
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

    @Test("count=100 exactly spans [10250,10349] → returns 10250")
    func allocateBandFullRange() throws {
        let base = try KubeletPortAllocator.allocateBand(
            usedPorts: [],
            count: 100,
            isAvailable: { _ in true }
        )
        #expect(base == 10250)
    }

    @Test("count=51 with base=10250 count=50 occupied → cannot fit in remaining 50, throws PortExhaustedError")
    func allocateBandNoRoomForLargeBand() throws {
        // [10250,10299] occupied; remaining is [10300,10349] = 50 ports → count=51 does not fit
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

// MARK: - ClusterDescriptor nodes Backward-Compatible Decoding Tests

@Suite("ClusterDescriptor.nodes backward compatibility")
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

    @Test("no nodes field → one host control-plane is filled in")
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

    @Test("nodes field present → used as-is")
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

    @Test("encode → decode round-trip preserves nodes")
    func roundTripWithNodes() throws {
        let paths = try ClusterPaths(name: "rt", home: "/tmp")
        let nodes: [NodeDescriptor] = [
            NodeDescriptor(name: "rt-host", role: .controlPlane, kubeletPort: 10250, gatewayIP: "192.168.101.5"),
            NodeDescriptor(name: "rt-worker", role: .worker, kubeletPort: 10251, gatewayIP: "192.168.101.6"),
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

    @Test("init(nodes:nil) → defaultHostNode is set in nodes")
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

    @Test("defaultHostNode gatewayIP is the subnet with the last octet replaced by .5")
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
