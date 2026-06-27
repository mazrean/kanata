// Tests/ClusterManagerTests/IngressFoundationTests.swift
//
// F1 Foundation tests.
// - ExtraPortMapping YAML parsing (cases where control-plane + worker both have mappings / no mappings)
// - ClusterDescriptor backward-compatible decoding (old JSON without new fields → default values)
// - Correctness of VIP range derivation

import Foundation
import Logging
import Testing

@testable import ClusterManager

// MARK: - ExtraPortMapping Parse Tests

@Suite("ClusterConfig: extraPortMappings parsing")
struct ClusterConfigExtraPortMappingsTests {

    private var parser: ClusterConfigParser {
        ClusterConfigParser(logger: Logger(label: "test"))
    }

    // MARK: Happy path: with mappings

    @Test("only control-plane has extraPortMappings")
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

        // control-plane mappings
        #expect(config.nodePortMappings.count == 1)
        let cpMappings = config.nodePortMappings[0]
        #expect(cpMappings.count == 2)

        let first = cpMappings[0]
        #expect(first.containerPort == 80)
        #expect(first.hostPort == 8080)
        #expect(first.protocol == "TCP")  // default
        #expect(first.listenAddress == "127.0.0.1")  // default

        let second = cpMappings[1]
        #expect(second.containerPort == 443)
        #expect(second.hostPort == 8443)
        #expect(second.protocol == "TCP")
        #expect(second.listenAddress == "0.0.0.0")
    }

    @Test("only worker has extraPortMappings")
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
        #expect(workerMappings[0].listenAddress == "127.0.0.1")  // default
    }

    @Test("both control-plane and worker have extraPortMappings")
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

    // MARK: Happy path: without mappings

    @Test("nodes with omitted extraPortMappings become empty arrays")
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

    @Test("nodePortMappings is empty when nodes is absent")
    func parseNoNodes() throws {
        let yaml = """
            kind: Cluster
            """
        let config = try parser.parse(yaml)
        #expect(config.nodePortMappings.isEmpty)
    }

    @Test("only one node has mappings, the other does not")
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
        #expect(config.nodePortMappings[0].isEmpty)  // control-plane: none
        #expect(config.nodePortMappings[1].count == 1)  // worker: present
        #expect(config.nodePortMappings[1][0].containerPort == 8080)
    }

    @Test("each of multiple workers has its own mappings")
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

    // MARK: Default values

    @Test("omitting protocol defaults to TCP")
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

    @Test("omitting listenAddress defaults to 127.0.0.1")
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

// MARK: - ClusterDescriptor Backward-Compatible Decoding Tests

@Suite("ClusterDescriptor backward-compatible decoding (new fields)")
struct ClusterDescriptorBackwardCompatTests {

    private let decoder: JSONDecoder = {
        let jsonDecoder = JSONDecoder()
        jsonDecoder.dateDecodingStrategy = .iso8601
        return jsonDecoder
    }()

    /// Legacy JSON without loadBalancerVIPStart/End or nodes[].extraPortMappings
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

    @Test("legacy JSON (no loadBalancerVIPStart/End) → filled in with defaults 200/250")
    func decodeLegacyVIPRange() throws {
        let data = Data(legacyJSON.utf8)
        let descriptor = try decoder.decode(ClusterDescriptor.self, from: data)
        #expect(descriptor.loadBalancerVIPStart == 200)
        #expect(descriptor.loadBalancerVIPEnd == 250)
    }

    @Test("legacy JSON (no nodes[].extraPortMappings) → filled in with empty array")
    func decodeLegacyNodeExtraPortMappings() throws {
        let data = Data(legacyJSON.utf8)
        let descriptor = try decoder.decode(ClusterDescriptor.self, from: data)
        #expect(descriptor.nodes.count == 1)
        #expect(descriptor.nodes[0].extraPortMappings.isEmpty)
    }

    @Test("legacy JSON (no nodes field at all) → default backfill + default values for all fields")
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
        // nodes backward compatibility
        #expect(descriptor.nodes.count == 1)
        #expect(descriptor.nodes[0].role == .controlPlane)
        // defaults for new fields
        #expect(descriptor.loadBalancerVIPStart == 200)
        #expect(descriptor.loadBalancerVIPEnd == 250)
        #expect(descriptor.nodes[0].extraPortMappings.isEmpty)
    }

    @Test("round-trip of JSON containing new fields")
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
                )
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

// MARK: - VIP Range Derivation Tests

@Suite("ClusterPaths: VIP range derivation")
struct ClusterPathsVIPTests {

    // MARK: loadBalancerVIPs

    @Test("default (start=200, end=250) produces a VIP list of 51 entries")
    func vipDefaultRange() {
        let vips = ClusterPaths.loadBalancerVIPs(subnet: "192.168.100.0")
        #expect(vips.count == 51)
        #expect(vips.first == "192.168.100.200")
        #expect(vips.last == "192.168.100.250")
    }

    @Test("all elements in the VIP list have the correct IP format")
    func vipListAllCorrect() {
        let vips = ClusterPaths.loadBalancerVIPs(subnet: "192.168.200.0")
        for (index, vip) in vips.enumerated() {
            #expect(vip == "192.168.200.\(200 + index)")
        }
    }

    @Test("empty array when start > end")
    func vipEmptyWhenStartGreaterThanEnd() {
        let vips = ClusterPaths.loadBalancerVIPs(subnet: "192.168.100.0", start: 250, end: 200)
        #expect(vips.isEmpty)
    }

    @Test("single entry when start == end")
    func vipSingleElement() {
        let vips = ClusterPaths.loadBalancerVIPs(subnet: "10.0.0.0", start: 200, end: 200)
        #expect(vips.count == 1)
        #expect(vips[0] == "10.0.0.200")
    }

    @Test("correct third octet is used for any given subnet")
    func vipSubnetVariants() {
        let vips100 = ClusterPaths.loadBalancerVIPs(subnet: "192.168.100.0")
        let vips101 = ClusterPaths.loadBalancerVIPs(subnet: "192.168.101.0")
        #expect(vips100[0] == "192.168.100.200")
        #expect(vips101[0] == "192.168.101.200")
    }

    @Test("invalid subnet format → empty array")
    func vipInvalidSubnet() {
        let vips = ClusterPaths.loadBalancerVIPs(subnet: "invalid")
        #expect(vips.isEmpty)
    }

    // MARK: loadBalancerVIP (index-based)

    @Test("index=0 → same IP as start")
    func vipIndexZero() {
        let vip = ClusterPaths.loadBalancerVIP(subnet: "192.168.100.0", index: 0)
        #expect(vip == "192.168.100.200")
    }

    @Test("index=50 → same IP as end (200+50=250)")
    func vipIndexLast() {
        let vip = ClusterPaths.loadBalancerVIP(subnet: "192.168.100.0", index: 50)
        #expect(vip == "192.168.100.250")
    }

    @Test("index=51 → nil because it is out of range")
    func vipIndexOutOfRange() {
        let vip = ClusterPaths.loadBalancerVIP(subnet: "192.168.100.0", index: 51)
        #expect(vip == nil)
    }

    @Test("correctly derived with custom start/end")
    func vipCustomRange() {
        let vip = ClusterPaths.loadBalancerVIP(subnet: "10.0.0.0", index: 0, start: 210, end: 220)
        #expect(vip == "10.0.0.210")
    }

    @Test("boundary values of custom start/end")
    func vipCustomRangeBoundary() {
        let vip = ClusterPaths.loadBalancerVIP(subnet: "10.0.0.0", index: 10, start: 210, end: 220)
        #expect(vip == "10.0.0.220")
    }

    @Test("nil when custom start/end is exceeded")
    func vipCustomRangeExceeded() {
        let vip = ClusterPaths.loadBalancerVIP(subnet: "10.0.0.0", index: 11, start: 210, end: 220)
        #expect(vip == nil)
    }

    @Test("invalid subnet format → nil")
    func vipIndexInvalidSubnet() {
        let vip = ClusterPaths.loadBalancerVIP(subnet: "bad", index: 0)
        #expect(vip == nil)
    }
}

// MARK: - ExtraPortMapping Type Tests

@Suite("ExtraPortMapping")
struct ExtraPortMappingTests {

    @Test("default values are correct")
    func defaults() {
        let mapping = ExtraPortMapping(containerPort: 80, hostPort: 8080)
        #expect(mapping.containerPort == 80)
        #expect(mapping.hostPort == 8080)
        #expect(mapping.protocol == "TCP")
        #expect(mapping.listenAddress == "127.0.0.1")
    }

    @Test("can be initialized with all fields specified")
    func allFields() {
        let mapping = ExtraPortMapping(
            containerPort: 53,
            hostPort: 5300,
            protocol: "UDP",
            listenAddress: "0.0.0.0"
        )
        #expect(mapping.containerPort == 53)
        #expect(mapping.hostPort == 5300)
        #expect(mapping.protocol == "UDP")
        #expect(mapping.listenAddress == "0.0.0.0")
    }

    @Test("Equatable: same values are equal")
    func equatable() {
        let first = ExtraPortMapping(containerPort: 80, hostPort: 8080)
        let second = ExtraPortMapping(containerPort: 80, hostPort: 8080)
        #expect(first == second)
    }

    @Test("Equatable: different fields are not equal")
    func equatableNotEqual() {
        let first = ExtraPortMapping(containerPort: 80, hostPort: 8080)
        let second = ExtraPortMapping(containerPort: 80, hostPort: 9090)
        #expect(first != second)
    }

    @Test("Codable round-trip")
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
