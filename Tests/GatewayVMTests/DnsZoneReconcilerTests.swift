// DnsZoneReconcilerTests — Unit tests for DnsZoneReconciler
//
// Reuses StubGatewayControl for GatewayControl.
// Asserts the contents of zone strings.

import Foundation
import GatewayVM
import Logging
import SwiftkubeModel
import Testing

// MARK: - Helpers

private func makeSvc(
    namespace: String = "default",
    name: String,
    uid: String,
    clusterIP: String,
    type: String? = nil
) -> core.v1.Service {
    core.v1.Service(
        metadata: meta.v1.ObjectMeta(
            name: name,
            namespace: namespace,
            uid: uid
        ),
        spec: core.v1.ServiceSpec(
            clusterIP: clusterIP,
            type: `type`
        )
    )
}

// MARK: - DnsZoneReconcilerTests

@Suite("DnsZoneReconciler")
struct DnsZoneReconcilerTests {

    // MARK: buildZoneData

    @Test("buildZoneData: single ClusterIP Service → A record generated")
    func testSingleService() async throws {
        let stub = StubGatewayControl()
        let reconciler = DnsZoneReconciler(
            gatewayControl: stub,
            clusterDomain: "cluster.local",
            logger: Logger(label: "test.dns")
        )

        let svc = makeSvc(name: "my-svc", uid: "uid-1", clusterIP: "10.96.1.1")
        let zone = await reconciler.buildZoneData(services: ["uid-1": svc])

        // FQDN must be generated
        #expect(zone.contains("10.96.1.1 my-svc.default.svc.cluster.local"))
    }

    @Test("buildZoneData: headless (clusterIP=None) without endpoints → no records")
    func testHeadlessNoEndpoints() async throws {
        let stub = StubGatewayControl()
        let reconciler = DnsZoneReconciler(
            gatewayControl: stub,
            clusterDomain: "cluster.local",
            logger: Logger(label: "test.dns")
        )

        let svc = makeSvc(name: "headless", uid: "uid-2", clusterIP: "None")
        let zone = await reconciler.buildZoneData(services: ["uid-2": svc])

        #expect(zone.isEmpty)
    }

    @Test("buildZoneData: headless (clusterIP=None) with ready endpoints → A records for each pod IP")
    func testHeadlessWithEndpoints() async throws {
        let stub = StubGatewayControl()
        let reconciler = DnsZoneReconciler(
            gatewayControl: stub,
            clusterDomain: "cluster.local",
            logger: Logger(label: "test.dns")
        )

        let svc = makeSvc(name: "headless-svc", uid: "uid-h1", clusterIP: "None")
        let slice = RawEndpointSlice(
            metadata: RawEndpointSliceMeta(
                namespace: "default",
                uid: "eps-1",
                labels: ["kubernetes.io/service-name": "headless-svc"]
            ),
            addressType: "IPv4",
            endpoints: [
                RawEndpoint(addresses: ["192.168.64.5"], conditions: RawEndpointConditions(ready: true)),
                RawEndpoint(addresses: ["192.168.64.6"], conditions: RawEndpointConditions(ready: true)),
            ]
        )
        let zone = await reconciler.buildZoneData(
            services: ["uid-h1": svc],
            endpointSlices: ["eps-1": slice]
        )

        #expect(zone.contains("192.168.64.5 headless-svc.default.svc.cluster.local"))
        #expect(zone.contains("192.168.64.6 headless-svc.default.svc.cluster.local"))
        let lines = zone.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 2)
    }

    @Test("buildZoneData: headless service excludes not-ready endpoints")
    func testHeadlessExcludesNotReady() async throws {
        let stub = StubGatewayControl()
        let reconciler = DnsZoneReconciler(
            gatewayControl: stub,
            clusterDomain: "cluster.local",
            logger: Logger(label: "test.dns")
        )

        let svc = makeSvc(name: "headless-svc", uid: "uid-h2", clusterIP: "None")
        let slice = RawEndpointSlice(
            metadata: RawEndpointSliceMeta(
                namespace: "default",
                uid: "eps-2",
                labels: ["kubernetes.io/service-name": "headless-svc"]
            ),
            addressType: "IPv4",
            endpoints: [
                RawEndpoint(addresses: ["192.168.64.5"], conditions: RawEndpointConditions(ready: true)),
                RawEndpoint(addresses: ["192.168.64.7"], conditions: RawEndpointConditions(ready: false)),
            ]
        )
        let zone = await reconciler.buildZoneData(
            services: ["uid-h2": svc],
            endpointSlices: ["eps-2": slice]
        )

        #expect(zone.contains("192.168.64.5 headless-svc.default.svc.cluster.local"))
        #expect(!zone.contains("192.168.64.7"))
        let lines = zone.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 1)
    }

    @Test("buildZoneData: headless service with nil ready condition defaults to ready")
    func testHeadlessNilReadyDefaultsTrue() async throws {
        let stub = StubGatewayControl()
        let reconciler = DnsZoneReconciler(
            gatewayControl: stub,
            clusterDomain: "cluster.local",
            logger: Logger(label: "test.dns")
        )

        let svc = makeSvc(name: "headless-svc", uid: "uid-h3", clusterIP: "None")
        let slice = RawEndpointSlice(
            metadata: RawEndpointSliceMeta(
                namespace: "default",
                uid: "eps-3",
                labels: ["kubernetes.io/service-name": "headless-svc"]
            ),
            addressType: "IPv4",
            endpoints: [
                RawEndpoint(addresses: ["192.168.64.8"], conditions: nil),
            ]
        )
        let zone = await reconciler.buildZoneData(
            services: ["uid-h3": svc],
            endpointSlices: ["eps-3": slice]
        )

        #expect(zone.contains("192.168.64.8 headless-svc.default.svc.cluster.local"))
    }

    @Test("buildZoneData: Service with empty string clusterIP is excluded")
    func testEmptyClusterIPExcluded() async throws {
        let stub = StubGatewayControl()
        let reconciler = DnsZoneReconciler(
            gatewayControl: stub,
            clusterDomain: "cluster.local",
            logger: Logger(label: "test.dns")
        )

        let svc = makeSvc(name: "no-ip", uid: "uid-3", clusterIP: "")
        let zone = await reconciler.buildZoneData(services: ["uid-3": svc])

        #expect(zone.isEmpty)
    }

    @Test("buildZoneData: multiple Services → multiple lines generated, deterministic sort order")
    func testMultipleServices() async throws {
        let stub = StubGatewayControl()
        let reconciler = DnsZoneReconciler(
            gatewayControl: stub,
            clusterDomain: "cluster.local",
            logger: Logger(label: "test.dns")
        )

        let svcA = makeSvc(namespace: "default", name: "alpha", uid: "uid-a", clusterIP: "10.96.1.1")
        let svcB = makeSvc(namespace: "default", name: "beta", uid: "uid-b", clusterIP: "10.96.1.2")
        let svcC = makeSvc(namespace: "kube-system", name: "kube-dns", uid: "uid-c", clusterIP: "10.96.0.10")

        let zone = await reconciler.buildZoneData(services: [
            "uid-a": svcA,
            "uid-b": svcB,
            "uid-c": svcC,
        ])

        // All 3 records must be present
        #expect(zone.contains("10.96.1.1 alpha.default.svc.cluster.local"))
        #expect(zone.contains("10.96.1.2 beta.default.svc.cluster.local"))
        #expect(zone.contains("10.96.0.10 kube-dns.kube-system.svc.cluster.local"))

        let lines = zone.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 3)
    }

    @Test("buildZoneData: kube-dns (10.96.0.10) is included")
    func testKubeDnsIncluded() async throws {
        let stub = StubGatewayControl()
        let reconciler = DnsZoneReconciler(
            gatewayControl: stub,
            clusterDomain: "cluster.local",
            logger: Logger(label: "test.dns")
        )

        let kubeDns = makeSvc(
            namespace: "kube-system",
            name: "kube-dns",
            uid: "uid-kd",
            clusterIP: "10.96.0.10"
        )
        let zone = await reconciler.buildZoneData(services: ["uid-kd": kubeDns])

        #expect(zone.contains("10.96.0.10 kube-dns.kube-system.svc.cluster.local"))
    }

    @Test("buildZoneData: custom clusterDomain is reflected")
    func testCustomClusterDomain() async throws {
        let stub = StubGatewayControl()
        let reconciler = DnsZoneReconciler(
            gatewayControl: stub,
            clusterDomain: "mycluster.local",
            logger: Logger(label: "test.dns")
        )

        let svc = makeSvc(name: "my-svc", uid: "uid-5", clusterIP: "10.96.1.5")
        let zone = await reconciler.buildZoneData(services: ["uid-5": svc])

        #expect(zone.contains("10.96.1.5 my-svc.default.svc.mycluster.local"))
        // "cluster.local" alone (not as a prefix) must not appear
        #expect(!zone.contains(" my-svc.default.svc.cluster.local"))
    }

    @Test("buildZoneData: empty Services → empty string")
    func testEmptyServices() async throws {
        let stub = StubGatewayControl()
        let reconciler = DnsZoneReconciler(
            gatewayControl: stub,
            clusterDomain: "cluster.local",
            logger: Logger(label: "test.dns")
        )

        let zone = await reconciler.buildZoneData(services: [:])
        #expect(zone.isEmpty)
    }

    @Test("buildZoneData: ExternalName Service (no clusterIP) is excluded")
    func testExternalNameExcluded() async throws {
        let stub = StubGatewayControl()
        let reconciler = DnsZoneReconciler(
            gatewayControl: stub,
            clusterDomain: "cluster.local",
            logger: Logger(label: "test.dns")
        )

        // ExternalName has no clusterIP (empty string or nil)
        let svc = core.v1.Service(
            metadata: meta.v1.ObjectMeta(
                name: "ext-svc",
                namespace: "default",
                uid: "uid-ext"
            ),
            spec: core.v1.ServiceSpec(
                clusterIP: nil,
                externalName: "example.com",
                type: "ExternalName"
            )
        )
        let zone = await reconciler.buildZoneData(services: ["uid-ext": svc])

        #expect(zone.isEmpty)
    }

    @Test("buildZoneData: deterministic sort order — same input produces same output")
    func testDeterministicOrdering() async throws {
        let stub = StubGatewayControl()
        let reconciler = DnsZoneReconciler(
            gatewayControl: stub,
            clusterDomain: "cluster.local",
            logger: Logger(label: "test.dns")
        )

        let services: [String: core.v1.Service] = [
            "uid-z": makeSvc(namespace: "default", name: "zoo", uid: "uid-z", clusterIP: "10.96.1.3"),
            "uid-a": makeSvc(namespace: "default", name: "alpha", uid: "uid-a", clusterIP: "10.96.1.1"),
            "uid-m": makeSvc(namespace: "default", name: "mid", uid: "uid-m", clusterIP: "10.96.1.2"),
        ]

        let zone1 = await reconciler.buildZoneData(services: services)
        let zone2 = await reconciler.buildZoneData(services: services)

        // Same input must produce same output
        #expect(zone1 == zone2)

        // Sort order: alpha < mid < zoo
        let lines = zone1.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 3)
        #expect(lines[0].contains("alpha.default"))
        #expect(lines[1].contains("mid.default"))
        #expect(lines[2].contains("zoo.default"))
    }

    @Test("buildZoneData: headless service with hostname endpoints → per-pod DNS entries emitted")
    func testHeadlessWithHostnameEndpoints() async throws {
        let stub = StubGatewayControl()
        let reconciler = DnsZoneReconciler(
            gatewayControl: stub,
            clusterDomain: "cluster.local",
            logger: Logger(label: "test.dns")
        )

        let svc = makeSvc(name: "web", uid: "uid-sts1", clusterIP: "None")
        let slice = RawEndpointSlice(
            metadata: RawEndpointSliceMeta(
                namespace: "default",
                uid: "eps-sts1",
                labels: ["kubernetes.io/service-name": "web"]
            ),
            addressType: "IPv4",
            endpoints: [
                RawEndpoint(addresses: ["192.168.64.10"], conditions: RawEndpointConditions(ready: true), hostname: "web-0"),
                RawEndpoint(addresses: ["192.168.64.11"], conditions: RawEndpointConditions(ready: true), hostname: "web-1"),
            ]
        )
        let zone = await reconciler.buildZoneData(
            services: ["uid-sts1": svc],
            endpointSlices: ["eps-sts1": slice]
        )

        // Service-level entries must be present.
        #expect(zone.contains("192.168.64.10 web.default.svc.cluster.local"))
        #expect(zone.contains("192.168.64.11 web.default.svc.cluster.local"))

        // Per-pod hostname entries must also be present.
        #expect(zone.contains("192.168.64.10 web-0.web.default.svc.cluster.local"))
        #expect(zone.contains("192.168.64.11 web-1.web.default.svc.cluster.local"))

        // 2 pods × 2 lines each = 4 total lines
        let lines = zone.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 4)
    }

    @Test("buildZoneData: headless service with nil hostname → no per-pod entries emitted")
    func testHeadlessWithNilHostnameNoPerPodEntry() async throws {
        let stub = StubGatewayControl()
        let reconciler = DnsZoneReconciler(
            gatewayControl: stub,
            clusterDomain: "cluster.local",
            logger: Logger(label: "test.dns")
        )

        let svc = makeSvc(name: "headless-svc", uid: "uid-h4", clusterIP: "None")
        let slice = RawEndpointSlice(
            metadata: RawEndpointSliceMeta(
                namespace: "default",
                uid: "eps-4",
                labels: ["kubernetes.io/service-name": "headless-svc"]
            ),
            addressType: "IPv4",
            endpoints: [
                RawEndpoint(addresses: ["192.168.64.20"], conditions: RawEndpointConditions(ready: true), hostname: nil),
            ]
        )
        let zone = await reconciler.buildZoneData(
            services: ["uid-h4": svc],
            endpointSlices: ["eps-4": slice]
        )

        #expect(zone.contains("192.168.64.20 headless-svc.default.svc.cluster.local"))
        let lines = zone.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 1)
    }

    // MARK: reconcile → applyDNSZone

    @Test("reconcile: applyDNSZone is called")
    func testReconcileCallsApply() async throws {
        let stub = StubGatewayControl()
        let reconciler = DnsZoneReconciler(
            gatewayControl: stub,
            clusterDomain: "cluster.local",
            logger: Logger(label: "test.dns")
        )

        let svc = makeSvc(name: "my-svc", uid: "uid-r1", clusterIP: "10.96.1.1")
        await reconciler.reconcile(services: ["uid-r1": svc])

        #expect(stub.appliedZones.count == 1)
        #expect(stub.appliedZones[0].contains("10.96.1.1"))
    }

    @Test("reconcile: does not crash when GatewayControl throws")
    func testReconcileHandlesError() async throws {
        let stub = StubGatewayControl()
        stub.shouldThrowDNS = true
        let reconciler = DnsZoneReconciler(
            gatewayControl: stub,
            clusterDomain: "cluster.local",
            logger: Logger(label: "test.dns")
        )

        await reconciler.reconcile(services: [:])
        #expect(stub.appliedZones.isEmpty)
    }
}
