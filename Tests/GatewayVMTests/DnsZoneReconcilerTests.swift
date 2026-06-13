// DnsZoneReconcilerTests — DnsZoneReconciler のユニットテスト
//
// GatewayControl は StubGatewayControl を再利用する。
// ゾーン文字列の内容を assert する。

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

    @Test("buildZoneData: 単一 ClusterIP Service → A レコード生成")
    func testSingleService() async throws {
        let stub = StubGatewayControl()
        let reconciler = DnsZoneReconciler(
            gatewayControl: stub,
            clusterDomain: "cluster.local",
            logger: Logger(label: "test.dns")
        )

        let svc = makeSvc(name: "my-svc", uid: "uid-1", clusterIP: "10.96.1.1")
        let zone = await reconciler.buildZoneData(services: ["uid-1": svc])

        // FQDN が生成されること
        #expect(zone.contains("10.96.1.1 my-svc.default.svc.cluster.local"))
    }

    @Test("buildZoneData: headless (clusterIP=None) は除外")
    func testHeadlessExcluded() async throws {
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

    @Test("buildZoneData: clusterIP が空文字列の Service は除外")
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

    @Test("buildZoneData: 複数 Service → 複数行生成、決定論的ソート順")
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

        // 3 レコードすべて存在
        #expect(zone.contains("10.96.1.1 alpha.default.svc.cluster.local"))
        #expect(zone.contains("10.96.1.2 beta.default.svc.cluster.local"))
        #expect(zone.contains("10.96.0.10 kube-dns.kube-system.svc.cluster.local"))

        let lines = zone.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 3)
    }

    @Test("buildZoneData: kube-dns (10.96.0.10) が含まれること")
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

    @Test("buildZoneData: カスタム clusterDomain が反映される")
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
        // "cluster.local" 単体(非プレフィックス)が含まれないことを確認
        #expect(!zone.contains(" my-svc.default.svc.cluster.local"))
    }

    @Test("buildZoneData: Service が空 → 空文字列")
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

    @Test("buildZoneData: ExternalName Service (clusterIP なし) は除外")
    func testExternalNameExcluded() async throws {
        let stub = StubGatewayControl()
        let reconciler = DnsZoneReconciler(
            gatewayControl: stub,
            clusterDomain: "cluster.local",
            logger: Logger(label: "test.dns")
        )

        // ExternalName は clusterIP を持たない (空文字列または未設定)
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

    @Test("buildZoneData: 決定論的なソート順 — 同じ入力から同じ出力")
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

        // 同じ入力なら同じ出力
        #expect(zone1 == zone2)

        // ソート順: alpha < mid < zoo
        let lines = zone1.components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 3)
        #expect(lines[0].contains("alpha.default"))
        #expect(lines[1].contains("mid.default"))
        #expect(lines[2].contains("zoo.default"))
    }

    // MARK: reconcile → applyDNSZone

    @Test("reconcile: applyDNSZone が呼ばれる")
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

    @Test("reconcile: GatewayControl が throw しても crash しない")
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
