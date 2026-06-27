// ProxyReconcilerTests — Unit tests for ProxyReconciler
//
// GatewayControl uses a stub implementation (StubGatewayControl) to
// assert the contents of nft ruleset strings.
// VM boot and actual nft application are not performed.

import Foundation
import GatewayVM
import Logging
import SwiftkubeModel
import Testing

// MARK: - StubGatewayControl

/// Test stub for GatewayControl. Records calls to applyNftRuleset / applyDNSZone.
final class StubGatewayControl: GatewayControl, @unchecked Sendable {
    var appliedRulesets: [String] = []
    var appliedZones: [String] = []
    var appliedVIPs: [[String]] = []
    var shouldThrow: Bool = false
    var shouldThrowDNS: Bool = false

    func ensureRunning() async throws {}

    func applyNftRuleset(_ ruleset: String) async throws {
        if shouldThrow { throw StubError.applyFailed }
        appliedRulesets.append(ruleset)
    }

    func applyDNSZone(_ zoneData: String) async throws {
        if shouldThrowDNS { throw StubError.applyFailed }
        appliedZones.append(zoneData)
    }

    // VIP assignment API added to the GatewayControl protocol by another contributor — no-op in tests.
    func applyVirtualIPs(_ vips: [String]) async throws {
        appliedVIPs.append(vips)
    }

    enum StubError: Error { case applyFailed }
}

// MARK: - Test Helpers

private struct ServicePortSpec {
    let name: String?
    let port: Int32
    let targetPort: Int32
    let proto: String
    let nodePort: Int32?
}

private func makeService(
    namespace: String = "default",
    name: String,
    uid: String,
    clusterIP: String,
    ports: [ServicePortSpec] = [],
    type: String = "ClusterIP",
    loadBalancerVIPs: [String] = []
) -> core.v1.Service {
    let svcPorts = ports.map { port in
        core.v1.ServicePort(
            name: port.name,
            nodePort: port.nodePort,
            port: port.port,
            protocol: port.proto,
            targetPort: IntOrString(integerLiteral: Int(port.targetPort))
        )
    }
    // Set LoadBalancer VIPs in status
    let status: core.v1.ServiceStatus? =
        loadBalancerVIPs.isEmpty
        ? nil
        : core.v1.ServiceStatus(
            loadBalancer: core.v1.LoadBalancerStatus(
                ingress: loadBalancerVIPs.map { ip in
                    core.v1.LoadBalancerIngress(ip: ip)
                }
            )
        )
    return core.v1.Service(
        metadata: meta.v1.ObjectMeta(
            name: name,
            namespace: namespace,
            uid: uid
        ),
        spec: core.v1.ServiceSpec(
            clusterIP: clusterIP,
            ports: svcPorts,
            type: `type`
        ),
        status: status
    )
}

private func makeEndpointSlice(
    namespace: String = "default",
    name: String,
    uid: String,
    serviceName: String,
    addresses: [[String]],  // per-endpoint addresses
    ports: [(name: String?, port: Int32, proto: String)] = [],
    ready: Bool = true
) -> RawEndpointSlice {
    let endpoints = addresses.map { addrs in
        RawEndpoint(
            addresses: addrs,
            conditions: RawEndpointConditions(ready: ready)
        )
    }
    let epPorts = ports.map { port in
        RawEndpointPort(
            name: port.name,
            port: port.port,
            protocol: port.proto
        )
    }
    return RawEndpointSlice(
        metadata: RawEndpointSliceMeta(
            namespace: namespace,
            uid: uid,
            labels: ["kubernetes.io/service-name": serviceName]
        ),
        addressType: "IPv4",
        endpoints: endpoints,
        ports: epPorts.isEmpty ? nil : epPorts
    )
}

// MARK: - Tests

@Suite("ProxyReconciler")
struct ProxyReconcilerTests {

    // MARK: buildNftRuleset

    @Test("buildNftRuleset: ClusterIP Service + 1 endpoint → DNAT rule generated")
    func testSingleEndpoint() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-1",
            clusterIP: "10.96.1.1",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
        )
        let slice = makeEndpointSlice(
            name: "my-svc-slice",
            uid: "slice-uid-1",
            serviceName: "my-svc",
            addresses: [["10.0.0.2"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-1": svc],
            endpointSlices: ["slice-uid-1": slice]
        )

        // Verify table and chain presence
        #expect(ruleset.contains("table ip kanata_proxy"))
        #expect(ruleset.contains("chain prerouting"))
        #expect(ruleset.contains("chain postrouting"))
        #expect(ruleset.contains("masquerade"))

        // Verify DNAT rule: single endpoint so no numgen. Gated by ct state new.
        #expect(ruleset.contains("ip daddr 10.96.1.1 tcp dport 80 ct state new dnat to 10.0.0.2:8080"))
        // numgen is not needed
        #expect(!ruleset.contains("numgen"))
        // ct state new must be present (evaluate new connections only)
        #expect(ruleset.contains("ct state new"))
    }

    @Test("buildNftRuleset: multiple endpoints → mark-based round-robin (N+1 rules)")
    func testMultipleEndpoints() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-2",
            clusterIP: "10.96.1.2",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
        )
        let slice = makeEndpointSlice(
            name: "my-svc-slice",
            uid: "slice-uid-2",
            serviceName: "my-svc",
            addresses: [["10.0.0.2"], ["10.0.0.3"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-2": svc],
            endpointSlices: ["slice-uid-2": slice]
        )

        // mark-based round-robin: N+1 rules (1 mark set line + N mark-specific dnat lines)
        // Line 1: sets mark to 0..1 via numgen inc (ct state new = new connections only)
        #expect(ruleset.contains("ip daddr 10.96.1.2 tcp dport 80 ct state new meta mark set numgen inc mod 2"))
        // Subsequent lines: DNAT to the corresponding backend per mark value
        #expect(ruleset.contains("ip daddr 10.96.1.2 tcp dport 80 ct state new meta mark 0 dnat to 10.0.0.2:8080"))
        #expect(ruleset.contains("ip daddr 10.96.1.2 tcp dport 80 ct state new meta mark 1 dnat to 10.0.0.3:8080"))
        // mark set line must appear before mark dnat lines (ordering guarantee)
        let markSetIdx = ruleset.range(of: "meta mark set numgen inc mod 2").map { ruleset.distance(from: ruleset.startIndex, to: $0.lowerBound) }
        let mark0DnatIdx = ruleset.range(of: "meta mark 0 dnat").map { ruleset.distance(from: ruleset.startIndex, to: $0.lowerBound) }
        if let setIdx = markSetIdx, let dnatIdx = mark0DnatIdx {
            #expect(setIdx < dnatIdx, "mark set rule must appear before mark dnat rule")
        }
    }

    @Test("buildNftRuleset: not-ready endpoints are excluded")
    func testNotReadyEndpointExcluded() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-3",
            clusterIP: "10.96.1.3",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
        )
        // Only 1 of 2 endpoints is ready
        let endpoints = [
            RawEndpoint(addresses: ["10.0.0.2"], conditions: RawEndpointConditions(ready: true)),
            RawEndpoint(addresses: ["10.0.0.3"], conditions: RawEndpointConditions(ready: false)),
        ]
        let slice = RawEndpointSlice(
            metadata: RawEndpointSliceMeta(
                namespace: "default",
                uid: "slice-uid-3",
                labels: ["kubernetes.io/service-name": "my-svc"]
            ),
            addressType: "IPv4",
            endpoints: endpoints,
            ports: [RawEndpointPort(name: "http", port: 8080, protocol: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-3": svc],
            endpointSlices: ["slice-uid-3": slice]
        )

        // Only the ready endpoint: no numgen, 10.0.0.2 only. Gated by ct state new.
        #expect(ruleset.contains("ip daddr 10.96.1.3 tcp dport 80 ct state new dnat to 10.0.0.2:8080"))
        #expect(!ruleset.contains("10.0.0.3"))
    }

    @Test("buildNftRuleset: zero ready endpoints → no rules generated")
    func testNoReadyEndpoints() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-4",
            clusterIP: "10.96.1.4",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
        )
        let slice = makeEndpointSlice(
            name: "my-svc-slice",
            uid: "slice-uid-4",
            serviceName: "my-svc",
            addresses: [["10.0.0.2"]],
            ports: [(name: "http", port: 8080, proto: "TCP")],
            ready: false
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-4": svc],
            endpointSlices: ["slice-uid-4": slice]
        )

        // No DNAT rules (table/chain skeleton remains)
        #expect(!ruleset.contains("dnat to"))
        #expect(ruleset.contains("table ip kanata_proxy"))
    }

    @Test("buildNftRuleset: ExternalName Service (empty clusterIP) is excluded")
    func testExternalNameExcluded() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // ExternalName has clusterIP == ""
        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-5",
            clusterIP: "",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)],
            type: "ExternalName"
        )
        let slice = makeEndpointSlice(
            name: "my-svc-slice",
            uid: "slice-uid-5",
            serviceName: "my-svc",
            addresses: [["10.0.0.2"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-5": svc],
            endpointSlices: ["slice-uid-5": slice]
        )

        // ExternalName clusterIP is empty → excluded by guard: no DNAT rule
        #expect(!ruleset.contains("dnat to"))
    }

    @Test("buildNftRuleset: headless Service (clusterIP=None) is excluded")
    func testHeadlessExcluded() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-6",
            clusterIP: "None",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
        )
        let slice = makeEndpointSlice(
            name: "my-svc-slice",
            uid: "slice-uid-6",
            serviceName: "my-svc",
            addresses: [["10.0.0.2"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-6": svc],
            endpointSlices: ["slice-uid-6": slice]
        )

        #expect(!ruleset.contains("dnat to"))
    }

    @Test("buildNftRuleset: multi-port Service → rule generated per port")
    func testMultiPort() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-7",
            clusterIP: "10.96.1.7",
            ports: [
                ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil),
                ServicePortSpec(name: "metrics", port: 9090, targetPort: 9090, proto: "TCP", nodePort: nil),
            ]
        )
        let slice = makeEndpointSlice(
            name: "my-svc-slice",
            uid: "slice-uid-7",
            serviceName: "my-svc",
            addresses: [["10.0.0.2"]],
            ports: [
                (name: "http", port: 8080, proto: "TCP"),
                (name: "metrics", port: 9090, proto: "TCP"),
            ]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-7": svc],
            endpointSlices: ["slice-uid-7": slice]
        )

        // A rule must be generated for each of the 2 ports
        #expect(ruleset.contains("tcp dport 80"))
        #expect(ruleset.contains("10.0.0.2:8080"))
        #expect(ruleset.contains("tcp dport 9090"))
        #expect(ruleset.contains("10.0.0.2:9090"))
    }

    @Test("buildNftRuleset: UDP ports are also supported")
    func testUDPPort() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // Verify UDP port support. Use an IP other than clusterDNS (10.96.0.10).
        let svc = makeService(
            name: "dns-svc",
            uid: "svc-uid-8",
            clusterIP: "10.96.0.20",
            ports: [ServicePortSpec(name: "dns", port: 53, targetPort: 5353, proto: "UDP", nodePort: nil)]
        )
        let slice = makeEndpointSlice(
            name: "dns-slice",
            uid: "slice-uid-8",
            serviceName: "dns-svc",
            addresses: [["10.0.0.5"]],
            ports: [(name: "dns", port: 5353, proto: "UDP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-8": svc],
            endpointSlices: ["slice-uid-8": slice]
        )

        #expect(ruleset.contains("udp dport 53 ct state new dnat to 10.0.0.5:5353"))
    }

    @Test("buildNftRuleset: EndpointSlice in a different namespace than the Service is not referenced")
    func testNamespaceisolation() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            namespace: "ns-a",
            name: "my-svc",
            uid: "svc-uid-9",
            clusterIP: "10.96.1.9",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
        )
        // EndpointSlice in ns-b — named my-svc but in a different namespace
        let slice = makeEndpointSlice(
            namespace: "ns-b",
            name: "my-svc-slice",
            uid: "slice-uid-9",
            serviceName: "my-svc",
            addresses: [["10.0.0.2"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-9": svc],
            endpointSlices: ["slice-uid-9": slice]
        )

        // EndpointSlice in a different namespace is ignored → no DNAT rule
        #expect(!ruleset.contains("dnat to"))
    }

    // MARK: reconcile → applyNftRuleset

    @Test("reconcile: applyNftRuleset is called")
    func testReconcileCallsApply() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-10",
            clusterIP: "10.96.1.10",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
        )
        let slice = makeEndpointSlice(
            name: "my-svc-slice",
            uid: "slice-uid-10",
            serviceName: "my-svc",
            addresses: [["10.0.0.2"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        await reconciler.reconcile(
            services: ["svc-uid-10": svc],
            endpointSlices: ["slice-uid-10": slice]
        )

        #expect(stub.appliedRulesets.count == 1)
        #expect(stub.appliedRulesets[0].contains("10.96.1.10"))
        #expect(stub.appliedRulesets[0].contains("10.0.0.2:8080"))
    }

    @Test("reconcile: does not crash when GatewayControl throws")
    func testReconcileHandlesError() async throws {
        let stub = StubGatewayControl()
        stub.shouldThrow = true
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // Confirm no crash even when throwing
        await reconciler.reconcile(
            services: [:],
            endpointSlices: [:]
        )
        // appliedRulesets remains empty
        #expect(stub.appliedRulesets.isEmpty)
    }

    // MARK: Atomic self-contained ruleset

    @Test("buildNftRuleset: atomic idiom — create/delete/recreate appears at the top")
    func testAtomicRulesetFormat() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-11",
            clusterIP: "10.96.1.11",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
        )
        let slice = makeEndpointSlice(
            name: "my-svc-slice",
            uid: "slice-uid-11",
            serviceName: "my-svc",
            addresses: [["10.0.0.2"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-11": svc],
            endpointSlices: ["slice-uid-11": slice]
        )

        let lines = ruleset.components(separatedBy: "\n")

        // The first 3 lines must follow the atomic idiom format
        #expect(lines.count >= 3)
        #expect(lines[0] == "table ip kanata_proxy")
        #expect(lines[1] == "delete table ip kanata_proxy")
        #expect(lines[2] == "table ip kanata_proxy {")
        // Body must contain the DNAT rule (gated by ct state new)
        #expect(ruleset.contains("ip daddr 10.96.1.11 tcp dport 80 ct state new dnat to 10.0.0.2:8080"))
    }

    @Test("buildNftRuleset: generates complete table/chain skeleton even with 0 Services")
    func testEmptyServicesProducesValidTable() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: [:],
            endpointSlices: [:]
        )

        let lines = ruleset.components(separatedBy: "\n")

        // Atomic idiom first 3 lines
        #expect(lines.count >= 3)
        #expect(lines[0] == "table ip kanata_proxy")
        #expect(lines[1] == "delete table ip kanata_proxy")
        #expect(lines[2] == "table ip kanata_proxy {")
        // prerouting / postrouting chains must always be present
        #expect(ruleset.contains("chain prerouting"))
        #expect(ruleset.contains("chain postrouting"))
        #expect(ruleset.contains("masquerade"))
        // No DNAT rules
        #expect(!ruleset.contains("dnat to"))
    }

    @Test("reconcile: called twice with the same snapshot, apply is invoked only once (idempotent skip)")
    func testIdempotentReconcile() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-13",
            clusterIP: "10.96.1.13",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
        )
        let slice = makeEndpointSlice(
            name: "my-svc-slice",
            uid: "slice-uid-13",
            serviceName: "my-svc",
            addresses: [["10.0.0.2"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        let services = ["svc-uid-13": svc]
        let slices = ["slice-uid-13": slice]

        // 1st call: first time, apply must be invoked
        await reconciler.reconcile(services: services, endpointSlices: slices)
        #expect(stub.appliedRulesets.count == 1)
        #expect(stub.appliedRulesets[0].contains("10.96.1.13"))

        // 2nd call: same snapshot → same generated ruleset → apply is skipped
        await reconciler.reconcile(services: services, endpointSlices: slices)
        #expect(stub.appliedRulesets.count == 1, "identical ruleset must skip the 2nd apply")

        // The atomic idiom must be present in the 1st apply
        #expect(stub.appliedRulesets[0].components(separatedBy: "\n")[0] == "table ip kanata_proxy")
        #expect(stub.appliedRulesets[0].components(separatedBy: "\n")[1] == "delete table ip kanata_proxy")
    }

    @Test("reconcile: re-apply is triggered when snapshot changes (skip only when identical)")
    func testIdempotentSkipClearsOnChange() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-14",
            clusterIP: "10.96.1.14",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
        )
        let slice1 = makeEndpointSlice(
            name: "my-svc-slice",
            uid: "slice-uid-14",
            serviceName: "my-svc",
            addresses: [["10.0.0.2"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )
        let slice2 = makeEndpointSlice(
            name: "my-svc-slice",
            uid: "slice-uid-14",
            serviceName: "my-svc",
            addresses: [["10.0.0.3"]],  // endpoint changed
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        // 1st call: initial apply
        await reconciler.reconcile(services: ["svc-uid-14": svc], endpointSlices: ["slice-uid-14": slice1])
        #expect(stub.appliedRulesets.count == 1)

        // 2nd call: identical → skipped
        await reconciler.reconcile(services: ["svc-uid-14": svc], endpointSlices: ["slice-uid-14": slice1])
        #expect(stub.appliedRulesets.count == 1)

        // 3rd call: endpoint changed → re-apply
        await reconciler.reconcile(services: ["svc-uid-14": svc], endpointSlices: ["slice-uid-14": slice2])
        #expect(stub.appliedRulesets.count == 2)
        #expect(stub.appliedRulesets[1].contains("10.0.0.3:8080"))
        #expect(!stub.appliedRulesets[1].contains("10.0.0.2:8080"))
    }

    // MARK: clusterDNS special handling

    @Test("buildNftRuleset: clusterDNS Service gets fixed DNAT to coreDNSIP:53 (no endpoint DNAT)")
    func testClusterDNSFixedDNAT() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            clusterDNS: "10.96.0.10",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // kube-dns Service (clusterIP == clusterDNS)
        let kubeDNSSvc = makeService(
            namespace: "kube-system",
            name: "kube-dns",
            uid: "svc-uid-dns",
            clusterIP: "10.96.0.10",
            ports: [
                ServicePortSpec(name: "dns", port: 53, targetPort: 53, proto: "UDP", nodePort: nil),
                ServicePortSpec(name: "dns-tcp", port: 53, targetPort: 53, proto: "TCP", nodePort: nil),
            ]
        )
        // kind-side CoreDNS EndpointSlice (not reachable via vmnet; verify it is not used)
        let kindCoreDNSSlice = makeEndpointSlice(
            namespace: "kube-system",
            name: "kube-dns-slice",
            uid: "slice-uid-dns",
            serviceName: "kube-dns",
            addresses: [["172.18.0.5"]],  // kind node-side IP
            ports: [(name: "dns", port: 53, proto: "UDP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-dns": kubeDNSSvc],
            endpointSlices: ["slice-uid-dns": kindCoreDNSSlice]
        )

        // Fixed DNAT to coreDNSIP:53 must be generated for both UDP and TCP (gated by ct state new)
        // ADR-0016: queries to clusterDNS are forwarded to the CoreDNS static pod (podSubnet.4), not gatewayIP
        #expect(ruleset.contains("ip daddr 10.96.0.10 udp dport 53 ct state new dnat to 192.168.210.4:53"))
        #expect(ruleset.contains("ip daddr 10.96.0.10 tcp dport 53 ct state new dnat to 192.168.210.4:53"))
        // Must not forward to gatewayIP:53
        #expect(!ruleset.contains("192.168.210.1:53"))
        // Must not DNAT to kind-side endpoint IP (172.18.0.5)
        #expect(!ruleset.contains("172.18.0.5"))
        // numgen must not be used
        #expect(!ruleset.contains("numgen"))
    }

    // MARK: DNS DNAT — presence/absence of kube-dns Service

    @Test("buildNftRuleset: no kube-dns Service → no DNS DNAT rule (reproduces F-DNS root cause)")
    func testNoDNSServiceMeansNoDNATRule() async throws {
        // Root cause of F-DNS: the kube-dns Service object is never created at startup,
        // so the ProxyReconciler snapshot contains no Service with clusterIP == clusterDNS,
        // and the DNAT branch (ProxyReconciler.swift:194) never fires.
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            clusterDNS: "10.96.0.10",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // Empty services map — simulates cluster state before Phase D creates kube-dns
        let ruleset = await reconciler.buildNftRuleset(
            services: [:],
            endpointSlices: [:]
        )

        // No DNS DNAT rule must be present (this is the broken state)
        #expect(!ruleset.contains("ip daddr 10.96.0.10 udp dport 53"))
        #expect(!ruleset.contains("ip daddr 10.96.0.10 tcp dport 53"))
        // Table skeleton still present
        #expect(ruleset.contains("table ip kanata_proxy"))
    }

    @Test("buildNftRuleset: kube-dns Service present → DNS DNAT rule for both UDP and TCP (fix for F-DNS)")
    func testKubeDNSServicePresentYieldsDNATRule() async throws {
        // Verifies that once Phase D creates the kube-dns Service, the DNAT branch fires
        // for both UDP/53 and TCP/53 pointing at coreDNSIP, with no EndpointSlice required.
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            clusterDNS: "10.96.0.10",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // kube-dns Service created by Phase D (selector-less; no EndpointSlice provided)
        let kubeDNSSvc = makeService(
            namespace: "kube-system",
            name: "kube-dns",
            uid: "svc-uid-kube-dns-phaseD",
            clusterIP: "10.96.0.10",
            ports: [
                ServicePortSpec(name: "dns", port: 53, targetPort: 53, proto: "UDP", nodePort: nil),
                ServicePortSpec(name: "dns-tcp", port: 53, targetPort: 53, proto: "TCP", nodePort: nil),
                ServicePortSpec(name: "metrics", port: 9153, targetPort: 9153, proto: "TCP", nodePort: nil),
            ]
        )

        // No EndpointSlice: the clusterDNS branch uses a fixed DNAT and never reads endpoints
        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-kube-dns-phaseD": kubeDNSSvc],
            endpointSlices: [:]
        )

        // Fixed DNAT to coreDNSIP:53 must be emitted for both protocols
        #expect(ruleset.contains("ip daddr 10.96.0.10 udp dport 53 ct state new dnat to 192.168.210.4:53"))
        #expect(ruleset.contains("ip daddr 10.96.0.10 tcp dport 53 ct state new dnat to 192.168.210.4:53"))
        // numgen must not be used (fixed DNAT, no endpoint round-robin)
        #expect(!ruleset.contains("numgen"))
        // The metrics port (9153/TCP) has clusterIP == clusterDNS so the branch fires and continues,
        // meaning no separate endpoint DNAT for 9153 is generated either.
        #expect(!ruleset.contains("dnat to 192.168.210.4:9153"))
    }

    // MARK: RawEndpointSlice JSON decode

    @Test("RawEndpointSlice: can decode JSON with endpoints=null (treated as empty array)")
    func testDecodeEndpointsNull() throws {
        let json = Data(
            """
            {
                "metadata": {"namespace": "default", "uid": "uid-1"},
                "addressType": "IPv4",
                "endpoints": null
            }
            """.utf8)
        let slice = try JSONDecoder().decode(RawEndpointSlice.self, from: json)
        #expect(slice.endpoints.isEmpty)
        #expect(slice.addressType == "IPv4")
    }

    @Test("RawEndpointSlice: can decode JSON with endpoints field omitted (treated as empty array)")
    func testDecodeEndpointsMissing() throws {
        let json = Data(
            """
            {
                "metadata": {"namespace": "default", "uid": "uid-2"},
                "addressType": "IPv4"
            }
            """.utf8)
        let slice = try JSONDecoder().decode(RawEndpointSlice.self, from: json)
        #expect(slice.endpoints.isEmpty)
    }

    @Test("RawEndpointSlice: can decode a list containing an endpoint with addresses=null")
    func testDecodeAddressesNull() throws {
        let json = Data(
            """
            {
                "metadata": {"namespace": "default", "uid": "uid-3"},
                "addressType": "IPv4",
                "endpoints": [
                    {"addresses": null, "conditions": {"ready": true}},
                    {"addresses": ["10.0.0.5"], "conditions": {"ready": true}}
                ]
            }
            """.utf8)
        let slice = try JSONDecoder().decode(RawEndpointSlice.self, from: json)
        #expect(slice.endpoints.count == 2)
        // null addresses must become an empty array
        #expect(slice.endpoints[0].addresses.isEmpty)
        #expect(slice.endpoints[1].addresses == ["10.0.0.5"])
    }

    @Test("buildNftRuleset: does not crash and generates DNAT even when map contains EndpointSlice with endpoints=null")
    func testNullEndpointSliceInMap() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-null",
            clusterIP: "10.96.1.50",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
        )
        // Slice with empty endpoints (reproduces state decoded from null)
        let emptySlice = RawEndpointSlice(
            metadata: RawEndpointSliceMeta(
                namespace: "default",
                uid: "slice-uid-empty",
                labels: ["kubernetes.io/service-name": "my-svc"]
            ),
            addressType: "IPv4",
            endpoints: []  // null→[]
        )
        // Normal slice with a ready endpoint
        let normalSlice = RawEndpointSlice(
            metadata: RawEndpointSliceMeta(
                namespace: "default",
                uid: "slice-uid-normal",
                labels: ["kubernetes.io/service-name": "my-svc"]
            ),
            addressType: "IPv4",
            endpoints: [RawEndpoint(addresses: ["10.0.0.9"], conditions: RawEndpointConditions(ready: true))],
            ports: [RawEndpointPort(name: "http", port: 8080, protocol: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-null": svc],
            endpointSlices: [
                "slice-uid-empty": emptySlice,
                "slice-uid-normal": normalSlice,
            ]
        )

        // DNAT must be generated using the endpoint from the normal slice (gated by ct state new)
        #expect(ruleset.contains("ip daddr 10.96.1.50 tcp dport 80 ct state new dnat to 10.0.0.9:8080"))
    }

    @Test("buildNftRuleset: regular Service (not clusterDNS) uses endpoint DNAT as usual")
    func testNonClusterDNSUsesEndpointDNAT() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            clusterDNS: "10.96.0.10",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // Regular Service (clusterIP != clusterDNS)
        let normalSvc = makeService(
            name: "my-svc",
            uid: "svc-uid-normal",
            clusterIP: "10.96.1.99",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
        )
        let slice = makeEndpointSlice(
            name: "my-svc-slice",
            uid: "slice-uid-normal",
            serviceName: "my-svc",
            addresses: [["10.0.0.7"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-normal": normalSvc],
            endpointSlices: ["slice-uid-normal": slice]
        )

        // Normal endpoint DNAT must be generated (gated by ct state new)
        #expect(ruleset.contains("ip daddr 10.96.1.99 tcp dport 80 ct state new dnat to 10.0.0.7:8080"))
        // gatewayIP:53 must not be present
        #expect(!ruleset.contains("192.168.210.1:53"))
    }

    // MARK: NodePort / LoadBalancer

    @Test("buildNftRuleset: NodePort Service → both clusterIP DNAT and nodePort DNAT are generated")
    func testNodePortService() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "np-svc",
            uid: "svc-uid-np1",
            clusterIP: "10.96.2.1",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: 30080)],
            type: "NodePort"
        )
        let slice = makeEndpointSlice(
            name: "np-svc-slice",
            uid: "slice-uid-np1",
            serviceName: "np-svc",
            addresses: [["10.0.0.10"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-np1": svc],
            endpointSlices: ["slice-uid-np1": slice]
        )

        // clusterIP DNAT: same as the existing ClusterIP logic
        #expect(ruleset.contains("ip daddr 10.96.2.1 tcp dport 80 ct state new dnat to 10.0.0.10:8080"))
        // nodePort DNAT: port-only match (no daddr condition, no fib daddr type local).
        // The node's InternalIP is the macOS host en0 address, not local to the gateway VM,
        // so fib daddr type local would reject pod→nodePort traffic.
        #expect(ruleset.contains("tcp dport 30080 ct state new dnat to 10.0.0.10:8080"))
        // nodePort rule must not contain ip daddr (do not hard-code gateway IP)
        let lines = ruleset.components(separatedBy: "\n")
        let nodePortLine = lines.first { $0.contains("dport 30080") }
        if let line = nodePortLine {
            #expect(!line.contains("ip daddr"), "nodePort rule must not contain ip daddr: \(line)")
            #expect(
                !line.contains("fib daddr type local"),
                "fib daddr type local must not be used (node InternalIP is not local to the gateway VM): \(line)")
        }
    }

    @Test("buildNftRuleset: NodePort Service with nil nodePort → no nodePort rule")
    func testNodePortNilSkipped() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // NodePort Service with nodePort: nil (simulates state before apiserver assigns a port number)
        let svc = makeService(
            name: "np-svc",
            uid: "svc-uid-np2",
            clusterIP: "10.96.2.2",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)],
            type: "NodePort"
        )
        let slice = makeEndpointSlice(
            name: "np-svc-slice",
            uid: "slice-uid-np2",
            serviceName: "np-svc",
            addresses: [["10.0.0.11"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-np2": svc],
            endpointSlices: ["slice-uid-np2": slice]
        )

        // clusterIP DNAT is generated
        #expect(ruleset.contains("ip daddr 10.96.2.2 tcp dport 80 ct state new dnat to 10.0.0.11:8080"))
        // nodePort rule is not generated (nodePort: nil → skipped)
        #expect(!ruleset.contains("dport 0"))
    }

    @Test("buildNftRuleset: NodePort Service, multiple endpoints → nodePort rule also uses mark-based round-robin")
    func testNodePortMultipleEndpoints() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "np-svc",
            uid: "svc-uid-np3",
            clusterIP: "10.96.2.3",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: 30083)],
            type: "NodePort"
        )
        let slice = makeEndpointSlice(
            name: "np-svc-slice",
            uid: "slice-uid-np3",
            serviceName: "np-svc",
            addresses: [["10.0.0.12"], ["10.0.0.13"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-np3": svc],
            endpointSlices: ["slice-uid-np3": slice]
        )

        // nodePort mark-based round-robin: N+1 rules (port-only match, no fib daddr type local)
        #expect(ruleset.contains("tcp dport 30083 ct state new meta mark set numgen inc mod 2"))
        #expect(ruleset.contains("tcp dport 30083 ct state new meta mark 0 dnat to 10.0.0.12:8080"))
        #expect(ruleset.contains("tcp dport 30083 ct state new meta mark 1 dnat to 10.0.0.13:8080"))
    }

    @Test("buildNftRuleset: LoadBalancer Service → all of clusterIP + nodePort + VIP DNAT are generated")
    func testLoadBalancerServiceAllRules() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "lb-svc",
            uid: "svc-uid-lb1",
            clusterIP: "10.96.3.1",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: 31080)],
            type: "LoadBalancer",
            loadBalancerVIPs: ["192.168.210.200"]
        )
        let slice = makeEndpointSlice(
            name: "lb-svc-slice",
            uid: "slice-uid-lb1",
            serviceName: "lb-svc",
            addresses: [["10.0.0.20"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-lb1": svc],
            endpointSlices: ["slice-uid-lb1": slice]
        )

        // 1. clusterIP DNAT
        #expect(ruleset.contains("ip daddr 10.96.3.1 tcp dport 80 ct state new dnat to 10.0.0.20:8080"))
        // 2. nodePort DNAT (port-only match, no fib daddr type local)
        #expect(ruleset.contains("tcp dport 31080 ct state new dnat to 10.0.0.20:8080"))
        let lines = ruleset.components(separatedBy: "\n")
        let nodePortLine = lines.first { $0.contains("dport 31080") }
        if let line = nodePortLine {
            #expect(!line.contains("ip daddr"), "nodePort rule must not contain ip daddr: \(line)")
            #expect(
                !line.contains("fib daddr type local"),
                "fib daddr type local must not be used (node InternalIP is not local to the gateway VM): \(line)")
        }
        // 3. VIP DNAT
        #expect(ruleset.contains("ip daddr 192.168.210.200 tcp dport 80 ct state new dnat to 10.0.0.20:8080"))
    }

    @Test("buildNftRuleset: LoadBalancer Service with no VIP status → no VIP DNAT (clusterIP + nodePort only)")
    func testLoadBalancerVIPStatusMissing() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // loadBalancerVIPs omitted → no VIP in status
        let svc = makeService(
            name: "lb-svc",
            uid: "svc-uid-lb2",
            clusterIP: "10.96.3.2",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: 31082)],
            type: "LoadBalancer"
                // loadBalancerVIPs: [] is the default → no VIP set in status
        )
        let slice = makeEndpointSlice(
            name: "lb-svc-slice",
            uid: "slice-uid-lb2",
            serviceName: "lb-svc",
            addresses: [["10.0.0.21"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-lb2": svc],
            endpointSlices: ["slice-uid-lb2": slice]
        )

        // clusterIP DNAT is generated
        #expect(ruleset.contains("ip daddr 10.96.3.2 tcp dport 80 ct state new dnat to 10.0.0.21:8080"))
        // nodePort DNAT is generated (port-only match, no fib daddr type local)
        #expect(ruleset.contains("tcp dport 31082 ct state new dnat to 10.0.0.21:8080"))
        // VIP DNAT is not generated (status not set → skipped; another contributor writes it back later)
        // Verified by confirming no IP in the LoadBalancerVIP pool (192.168.210.200-250) appears
        let hasVIPDNAT = ruleset.components(separatedBy: "\n").contains { line in
            line.contains("ip daddr 192.168.210.2") && line.contains("dnat to")
        }
        #expect(!hasVIPDNAT, "VIP DNAT rule must not be generated when VIP status is not set")
    }

    @Test("buildNftRuleset: LoadBalancer Service with multiple VIPs → rule generated per VIP")
    func testLoadBalancerMultipleVIPs() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "lb-svc",
            uid: "svc-uid-lb3",
            clusterIP: "10.96.3.3",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: 31083)],
            type: "LoadBalancer",
            loadBalancerVIPs: ["192.168.210.201", "192.168.210.202"]
        )
        let slice = makeEndpointSlice(
            name: "lb-svc-slice",
            uid: "slice-uid-lb3",
            serviceName: "lb-svc",
            addresses: [["10.0.0.22"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-lb3": svc],
            endpointSlices: ["slice-uid-lb3": slice]
        )

        // A DNAT rule must be generated for each VIP
        #expect(ruleset.contains("ip daddr 192.168.210.201 tcp dport 80 ct state new dnat to 10.0.0.22:8080"))
        #expect(ruleset.contains("ip daddr 192.168.210.202 tcp dport 80 ct state new dnat to 10.0.0.22:8080"))
    }

    // MARK: nodePort port-only match tests (fib daddr type local removed)

    @Test("buildNftRuleset: NodePort nodePort rule uses port-only match (no fib daddr type local)")
    func testNodePortNoFibDaddrTypeLocal() async throws {
        // The node's InternalIP is the macOS host's en0 address, which is NOT an address
        // local to the gateway VM. `fib daddr type local` would reject pod→nodePort traffic.
        // Verify that nodePort rules use port-only matching so pods can reach NodePort services.
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "fib-svc",
            uid: "svc-uid-fib1",
            clusterIP: "10.96.4.1",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: 30999)],
            type: "NodePort"
        )
        let slice = makeEndpointSlice(
            name: "fib-svc-slice",
            uid: "slice-uid-fib1",
            serviceName: "fib-svc",
            addresses: [["10.0.1.1"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-fib1": svc],
            endpointSlices: ["slice-uid-fib1": slice]
        )

        // nodePort rule must exist with port-only match
        let lines = ruleset.components(separatedBy: "\n")
        let nodePortLine = lines.first { $0.contains("dport 30999") }
        #expect(nodePortLine != nil, "nodePort rule must exist")
        if let line = nodePortLine {
            #expect(
                !line.contains("fib daddr type local"),
                "fib daddr type local must not be used (node InternalIP is not local to the gateway VM): \(line)")
            #expect(!line.contains("ip daddr"), "must not be fixed to a specific IP (same rule applies across all gateways): \(line)")
            #expect(line.contains("ct state new"), "ct state new must be present: \(line)")
        }
        // clusterIP DNAT has no fib condition (unchanged)
        #expect(ruleset.contains("ip daddr 10.96.4.1 tcp dport 80 ct state new dnat to 10.0.1.1:8080"))
    }

    @Test("buildNftRuleset: LoadBalancer nodePort rule also uses port-only match (no fib daddr type local)")
    func testLoadBalancerNodePortNoFibDaddrTypeLocal() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "lb-fib-svc",
            uid: "svc-uid-fib2",
            clusterIP: "10.96.4.2",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: 31999)],
            type: "LoadBalancer",
            loadBalancerVIPs: ["192.168.210.210"]
        )
        let slice = makeEndpointSlice(
            name: "lb-fib-svc-slice",
            uid: "slice-uid-fib2",
            serviceName: "lb-fib-svc",
            addresses: [["10.0.1.2"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-fib2": svc],
            endpointSlices: ["slice-uid-fib2": slice]
        )

        // nodePort rule must use port-only match (no fib daddr type local)
        let lines = ruleset.components(separatedBy: "\n")
        let nodePortLine = lines.first { $0.contains("dport 31999") }
        if let line = nodePortLine {
            #expect(!line.contains("fib daddr type local"), "fib daddr type local must not be used for LoadBalancer nodePort either: \(line)")
        }
        // clusterIP DNAT and VIP DNAT have ip daddr specified (unchanged)
        #expect(ruleset.contains("ip daddr 10.96.4.2 tcp dport 80 ct state new dnat to 10.0.1.2:8080"))
        #expect(ruleset.contains("ip daddr 192.168.210.210 tcp dport 80 ct state new dnat to 10.0.1.2:8080"))
    }

    @Test("buildNftRuleset: ClusterIP and NodePort coexist without mark number conflicts")
    func testClusterIPAndNodePortMarkNoConflict() async throws {
        // When a ClusterIP Service and a NodePort Service exist simultaneously, verify that
        // their respective mark-based round-robin rules do not reference each other's mark values.
        // (marks are issued per-rule within prerouting and are isolated by different daddr/dport conditions)
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // ClusterIP Service: 2 endpoints → mark-based round-robin
        let clusterSvc = makeService(
            name: "cluster-svc",
            uid: "svc-uid-mark1",
            clusterIP: "10.96.5.1",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)],
            type: "ClusterIP"
        )
        let clusterSlice = makeEndpointSlice(
            name: "cluster-svc-slice",
            uid: "slice-uid-mark1",
            serviceName: "cluster-svc",
            addresses: [["10.0.2.1"], ["10.0.2.2"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        // NodePort Service: 2 endpoints → mark-based round-robin
        let nodeSvc = makeService(
            name: "node-svc",
            uid: "svc-uid-mark2",
            clusterIP: "10.96.5.2",
            ports: [ServicePortSpec(name: "http", port: 80, targetPort: 9090, proto: "TCP", nodePort: 30500)],
            type: "NodePort"
        )
        let nodeSlice = makeEndpointSlice(
            name: "node-svc-slice",
            uid: "slice-uid-mark2",
            serviceName: "node-svc",
            addresses: [["10.0.2.3"], ["10.0.2.4"]],
            ports: [(name: "http", port: 9090, proto: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-mark1": clusterSvc, "svc-uid-mark2": nodeSvc],
            endpointSlices: ["slice-uid-mark1": clusterSlice, "slice-uid-mark2": nodeSlice]
        )

        // ClusterIP mark rules: conditioned on ip daddr
        #expect(ruleset.contains("ip daddr 10.96.5.1 tcp dport 80 ct state new meta mark set numgen inc mod 2"))
        #expect(ruleset.contains("ip daddr 10.96.5.1 tcp dport 80 ct state new meta mark 0 dnat to 10.0.2.1:8080"))
        #expect(ruleset.contains("ip daddr 10.96.5.1 tcp dport 80 ct state new meta mark 1 dnat to 10.0.2.2:8080"))

        // NodePort clusterIP-side mark rules: conditioned on ip daddr
        #expect(ruleset.contains("ip daddr 10.96.5.2 tcp dport 80 ct state new meta mark set numgen inc mod 2"))
        // NodePort nodePort-side mark rules: port-only match (no fib daddr type local)
        #expect(ruleset.contains("tcp dport 30500 ct state new meta mark set numgen inc mod 2"))
        #expect(ruleset.contains("tcp dport 30500 ct state new meta mark 0 dnat to 10.0.2.3:9090"))
        #expect(ruleset.contains("tcp dport 30500 ct state new meta mark 1 dnat to 10.0.2.4:9090"))

        // Each rule is properly isolated by daddr/dport, and mark values are independent:
        // nodePort rules must not contain ip daddr or fib daddr type local
        let nodePortMarkLine = ruleset.components(separatedBy: "\n").first { $0.contains("dport 30500") && $0.contains("mark 0 dnat") }
        if let line = nodePortMarkLine {
            #expect(!line.contains("ip daddr"), "ip daddr must not appear in nodePort rule: \(line)")
            #expect(!line.contains("fib daddr type local"), "fib daddr type local must not appear in nodePort rule: \(line)")
        }
        // clusterIP rules must contain ip daddr (unchanged)
        let clusterMarkLine = ruleset.components(separatedBy: "\n").first { $0.contains("10.96.5.1") && $0.contains("mark 0 dnat") }
        if let line = clusterMarkLine {
            #expect(line.contains("ip daddr"), "ip daddr must appear in clusterIP rule: \(line)")
        }
    }

    @Test("buildNftRuleset: named targetPort + no EndpointSlice ports → no rule generated")
    func testNamedTargetPortWithNoSlicePorts() async throws {
        // When targetPort is a named string and the EndpointSlice has no ports,
        // resolveTargetPort returns nil and the rule is skipped.
        // (warning log is not verified; only the behavior is checked)
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // Create a Service with targetPort as the named string "http".
        // Since makeService uses IntOrString(integerLiteral:), construct it directly here.
        let svcPorts = [
            core.v1.ServicePort(
                name: "http",
                nodePort: nil,
                port: 80,
                protocol: "TCP",
                targetPort: IntOrString(stringLiteral: "http")  // named targetPort
            )
        ]
        let svc = core.v1.Service(
            metadata: meta.v1.ObjectMeta(
                name: "named-tp-svc",
                namespace: "default",
                uid: "svc-uid-named1"
            ),
            spec: core.v1.ServiceSpec(
                clusterIP: "10.96.6.1",
                ports: svcPorts,
                type: "ClusterIP"
            )
        )

        // EndpointSlice without ports (ports: nil)
        let slice = RawEndpointSlice(
            metadata: RawEndpointSliceMeta(
                namespace: "default",
                uid: "slice-uid-named1",
                labels: ["kubernetes.io/service-name": "named-tp-svc"]
            ),
            addressType: "IPv4",
            endpoints: [RawEndpoint(addresses: ["10.0.3.1"], conditions: RawEndpointConditions(ready: true))],
            ports: nil  // no ports → resolveTargetPort returns nil
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-named1": svc],
            endpointSlices: ["slice-uid-named1": slice]
        )

        // No DNAT rule must be generated because targetPort cannot be resolved
        // (the endpoint at 10.0.3.1 exists but is skipped due to unknown targetPort)
        #expect(!ruleset.contains("dnat to 10.0.3.1"), "named targetPort + no ports → no rule generated")
        // table skeleton must remain
        #expect(ruleset.contains("table ip kanata_proxy"))
    }

    @Test("buildNftRuleset: named targetPort + resolved EndpointSlice ports → DNAT targets resolved port")
    func testNamedTargetPortResolvedFromSlicePorts() async throws {
        // The realistic case: kube-controller-manager resolves the named targetPort "http"
        // against the backing pod's container port and publishes the resolved integer (8080)
        // in EndpointSlice.ports[].port, keyed by the Service port name "http".
        // resolveTargetPort must match by name and use the resolved 8080 — NOT the Service
        // port 80 — as the DNAT target.
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // Service port: name "http", port 80, targetPort named "http".
        // makeService only takes integer targetPorts, so construct the ServicePort directly.
        let svc = core.v1.Service(
            metadata: meta.v1.ObjectMeta(
                name: "named-tp-resolved",
                namespace: "default",
                uid: "svc-uid-named-res1"
            ),
            spec: core.v1.ServiceSpec(
                clusterIP: "10.96.7.1",
                ports: [
                    core.v1.ServicePort(
                        name: "http",
                        nodePort: nil,
                        port: 80,
                        protocol: "TCP",
                        targetPort: IntOrString(stringLiteral: "http")  // named targetPort
                    )
                ],
                type: "ClusterIP"
            )
        )

        // EndpointSlice with the resolved port published under the same name "http" → 8080.
        let slice = makeEndpointSlice(
            name: "named-tp-resolved-slice",
            uid: "slice-uid-named-res1",
            serviceName: "named-tp-resolved",
            addresses: [["10.0.4.1"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-named-res1": svc],
            endpointSlices: ["slice-uid-named-res1": slice]
        )

        // DNAT must target the resolved container port 8080, matched on the Service port 80.
        #expect(
            ruleset.contains("ip daddr 10.96.7.1 tcp dport 80 ct state new dnat to 10.0.4.1:8080"),
            "named targetPort must resolve to the EndpointSlice port (8080), not the Service port (80)")
        // The Service port 80 must not leak in as the DNAT target.
        // (":80" is checked with a trailing boundary so it does not match ":8080".)
        #expect(
            !ruleset.contains("dnat to 10.0.4.1:80\n") && !ruleset.hasSuffix("dnat to 10.0.4.1:80"),
            "Service port 80 must not be used as the DNAT target")
    }

    @Test("buildNftRuleset: unnamed single port (svc name nil + slice name nil) → matches resolved port")
    func testUnnamedSinglePortMatches() async throws {
        // Single-port Services may omit the port name. Both Service port name and
        // EndpointSlice port name are nil; resolveTargetPort must still match (proto-only)
        // and use the slice's resolved port.
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // Service: unnamed port 80, integer targetPort intentionally absent in the slice path —
        // we want the slice's port (8080) to win, proving name-nil matching works.
        let svc = core.v1.Service(
            metadata: meta.v1.ObjectMeta(
                name: "unnamed-port-svc",
                namespace: "default",
                uid: "svc-uid-unnamed1"
            ),
            spec: core.v1.ServiceSpec(
                clusterIP: "10.96.8.1",
                ports: [
                    core.v1.ServicePort(
                        name: nil,  // unnamed
                        nodePort: nil,
                        port: 80,
                        protocol: "TCP",
                        targetPort: IntOrString(stringLiteral: "http")  // named → must resolve via slice
                    )
                ],
                type: "ClusterIP"
            )
        )

        // EndpointSlice port with name nil and resolved port 8080.
        let slice = makeEndpointSlice(
            name: "unnamed-port-slice",
            uid: "slice-uid-unnamed1",
            serviceName: "unnamed-port-svc",
            addresses: [["10.0.5.1"]],
            ports: [(name: nil, port: 8080, proto: "TCP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-unnamed1": svc],
            endpointSlices: ["slice-uid-unnamed1": slice]
        )

        #expect(
            ruleset.contains("ip daddr 10.96.8.1 tcp dport 80 ct state new dnat to 10.0.5.1:8080"),
            "unnamed port must match by protocol and resolve to the slice port (8080)")
    }
}
