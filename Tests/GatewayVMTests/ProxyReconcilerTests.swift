// ProxyReconcilerTests — ProxyReconciler のユニットテスト
//
// GatewayControl はスタブ実装 (StubGatewayControl) を使い、
// nft ルールセット文字列の内容を assert する。
// VM ブートや実際の nft 適用は行わない。

import Foundation
import GatewayVM
import Logging
import SwiftkubeModel
import Testing

// MARK: - StubGatewayControl

/// テスト用の GatewayControl スタブ。applyNftRuleset / applyDNSZone の呼び出しを記録する。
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

    // GatewayControl プロトコルに別担当が追加した VIP 付与 API — テストでは空実装。
    func applyVirtualIPs(_ vips: [String]) async throws {
        appliedVIPs.append(vips)
    }

    enum StubError: Error { case applyFailed }
}

// MARK: - Test Helpers

private func makeService(
    namespace: String = "default",
    name: String,
    uid: String,
    clusterIP: String,
    ports: [(name: String?, port: Int32, targetPort: Int32, proto: String, nodePort: Int32?)] = [],
    type: String = "ClusterIP",
    loadBalancerVIPs: [String] = []
) -> core.v1.Service {
    let svcPorts = ports.map { p in
        core.v1.ServicePort(
            name: p.name,
            nodePort: p.nodePort,
            port: p.port,
            protocol: p.proto,
            targetPort: IntOrString(integerLiteral: Int(p.targetPort))
        )
    }
    // LoadBalancer VIP を status に設定する
    let status: core.v1.ServiceStatus? = loadBalancerVIPs.isEmpty ? nil : core.v1.ServiceStatus(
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
    let epPorts = ports.map { p in
        RawEndpointPort(
            name: p.name,
            port: p.port,
            protocol: p.proto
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

    @Test("buildNftRuleset: ClusterIP Service + 1 endpoint → DNAT ルール生成")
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
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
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

        // table と chain の存在確認
        #expect(ruleset.contains("table ip kanata_proxy"))
        #expect(ruleset.contains("chain prerouting"))
        #expect(ruleset.contains("chain postrouting"))
        #expect(ruleset.contains("masquerade"))

        // DNAT ルール確認: 1 endpoint なので numgen なし。ct state new でゲート。
        #expect(ruleset.contains("ip daddr 10.96.1.1 tcp dport 80 ct state new dnat to 10.0.0.2:8080"))
        // numgen は不要
        #expect(!ruleset.contains("numgen"))
        // ct state new が含まれること(新規コネクションのみ評価)
        #expect(ruleset.contains("ct state new"))
    }

    @Test("buildNftRuleset: 複数 endpoint → mark ベース round-robin(N+1 ルール)")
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
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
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

        // mark ベース round-robin: N+1 ルール(mark set 1 行 + mark 別 dnat N 行)
        // 1 行目: numgen inc で mark を 0..1 に設定(ct state new = 新規接続のみ)
        #expect(ruleset.contains("ip daddr 10.96.1.2 tcp dport 80 ct state new meta mark set numgen inc mod 2"))
        // 2 行目以降: mark 値ごとに対応 backend へ DNAT
        #expect(ruleset.contains("ip daddr 10.96.1.2 tcp dport 80 ct state new meta mark 0 dnat to 10.0.0.2:8080"))
        #expect(ruleset.contains("ip daddr 10.96.1.2 tcp dport 80 ct state new meta mark 1 dnat to 10.0.0.3:8080"))
        // mark set 行が mark dnat 行より前に出力されること(順序保証)
        let markSetIdx  = ruleset.range(of: "meta mark set numgen inc mod 2").map { ruleset.distance(from: ruleset.startIndex, to: $0.lowerBound) }
        let mark0DnatIdx = ruleset.range(of: "meta mark 0 dnat").map { ruleset.distance(from: ruleset.startIndex, to: $0.lowerBound) }
        if let setIdx = markSetIdx, let dnatIdx = mark0DnatIdx {
            #expect(setIdx < dnatIdx, "mark set ルールが mark dnat ルールより前に出力されること")
        }
    }

    @Test("buildNftRuleset: not-ready endpoint は除外される")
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
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
        )
        // 2 endpoint のうち 1 つだけ ready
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

        // ready な endpoint のみ: numgen なし、10.0.0.2 のみ。ct state new でゲート。
        #expect(ruleset.contains("ip daddr 10.96.1.3 tcp dport 80 ct state new dnat to 10.0.0.2:8080"))
        #expect(!ruleset.contains("10.0.0.3"))
    }

    @Test("buildNftRuleset: ready endpoint がゼロ → ルール生成なし")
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
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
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

        // DNAT ルールがないこと (table/chain 骨格は残る)
        #expect(!ruleset.contains("dnat to"))
        #expect(ruleset.contains("table ip kanata_proxy"))
    }

    @Test("buildNftRuleset: ExternalName Service (clusterIP 空) は除外")
    func testExternalNameExcluded() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // ExternalName は clusterIP が "" になる
        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-5",
            clusterIP: "",
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)],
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

        // ExternalName は clusterIP が空 → guard で除外される: DNAT ルールなし
        #expect(!ruleset.contains("dnat to"))
    }

    @Test("buildNftRuleset: headless Service (clusterIP=None) は除外")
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
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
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

    @Test("buildNftRuleset: multi-port Service → ポートごとにルール生成")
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
                (name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil),
                (name: "metrics", port: 9090, targetPort: 9090, proto: "TCP", nodePort: nil),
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

        // 2 つのポートそれぞれにルールが生成されること
        #expect(ruleset.contains("tcp dport 80"))
        #expect(ruleset.contains("10.0.0.2:8080"))
        #expect(ruleset.contains("tcp dport 9090"))
        #expect(ruleset.contains("10.0.0.2:9090"))
    }

    @Test("buildNftRuleset: UDP ポートも対応")
    func testUDPPort() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // UDP ポートのサポート確認。clusterDNS (10.96.0.10) 以外の IP を使う。
        let svc = makeService(
            name: "dns-svc",
            uid: "svc-uid-8",
            clusterIP: "10.96.0.20",
            ports: [(name: "dns", port: 53, targetPort: 5353, proto: "UDP", nodePort: nil)]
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

    @Test("buildNftRuleset: Service と namespace が異なる EndpointSlice は参照されない")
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
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
        )
        // ns-b の EndpointSlice — my-svc という名前だが namespace が違う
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

        // 別の namespace の EndpointSlice は無視 → DNAT ルールなし
        #expect(!ruleset.contains("dnat to"))
    }

    // MARK: reconcile → applyNftRuleset

    @Test("reconcile: applyNftRuleset が呼ばれる")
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
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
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

    @Test("reconcile: GatewayControl が throw しても crash しない")
    func testReconcileHandlesError() async throws {
        let stub = StubGatewayControl()
        stub.shouldThrow = true
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // throw してもクラッシュしないことを確認
        await reconciler.reconcile(
            services: [:],
            endpointSlices: [:]
        )
        // appliedRulesets は空のまま
        #expect(stub.appliedRulesets.isEmpty)
    }

    // MARK: アトミック自己完結ルールセット

    @Test("buildNftRuleset: アトミックイディオム — create/delete/recreate が先頭に含まれる")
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
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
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

        // 先頭 3 行がアトミックイディオムの形式であること
        #expect(lines.count >= 3)
        #expect(lines[0] == "table ip kanata_proxy")
        #expect(lines[1] == "delete table ip kanata_proxy")
        #expect(lines[2] == "table ip kanata_proxy {")
        // 本体に DNAT ルールが含まれること(ct state new でゲート)
        #expect(ruleset.contains("ip daddr 10.96.1.11 tcp dport 80 ct state new dnat to 10.0.0.2:8080"))
    }

    @Test("buildNftRuleset: Service 0 件でも完全な table/chain 骨格を生成する")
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

        // アトミックイディオム先頭 3 行
        #expect(lines.count >= 3)
        #expect(lines[0] == "table ip kanata_proxy")
        #expect(lines[1] == "delete table ip kanata_proxy")
        #expect(lines[2] == "table ip kanata_proxy {")
        // prerouting / postrouting chain は必ず含まれること
        #expect(ruleset.contains("chain prerouting"))
        #expect(ruleset.contains("chain postrouting"))
        #expect(ruleset.contains("masquerade"))
        // DNAT ルールはないこと
        #expect(!ruleset.contains("dnat to"))
    }

    @Test("reconcile: 同一スナップショットで 2 回呼ばれた場合、apply は 1 回だけ(冪等スキップ)")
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
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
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

        // 1 回目: 初回なので必ず apply が呼ばれる
        await reconciler.reconcile(services: services, endpointSlices: slices)
        #expect(stub.appliedRulesets.count == 1)
        #expect(stub.appliedRulesets[0].contains("10.96.1.13"))

        // 2 回目: 同一スナップショット → 生成 ruleset も同一 → apply はスキップ
        await reconciler.reconcile(services: services, endpointSlices: slices)
        #expect(stub.appliedRulesets.count == 1, "同一 ruleset は 2 回目の apply をスキップすること")

        // アトミックイディオムが 1 回目の apply に含まれること
        #expect(stub.appliedRulesets[0].components(separatedBy: "\n")[0] == "table ip kanata_proxy")
        #expect(stub.appliedRulesets[0].components(separatedBy: "\n")[1] == "delete table ip kanata_proxy")
    }

    @Test("reconcile: スナップショットが変化したら再 apply される(スキップは同一時のみ)")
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
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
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
            addresses: [["10.0.0.3"]],  // endpoint が変化
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        // 1 回目: 初回適用
        await reconciler.reconcile(services: ["svc-uid-14": svc], endpointSlices: ["slice-uid-14": slice1])
        #expect(stub.appliedRulesets.count == 1)

        // 2 回目: 同一 → スキップ
        await reconciler.reconcile(services: ["svc-uid-14": svc], endpointSlices: ["slice-uid-14": slice1])
        #expect(stub.appliedRulesets.count == 1)

        // 3 回目: endpoint 変化 → 再 apply
        await reconciler.reconcile(services: ["svc-uid-14": svc], endpointSlices: ["slice-uid-14": slice2])
        #expect(stub.appliedRulesets.count == 2)
        #expect(stub.appliedRulesets[1].contains("10.0.0.3:8080"))
        #expect(!stub.appliedRulesets[1].contains("10.0.0.2:8080"))
    }

    // MARK: clusterDNS 特別扱い

    @Test("buildNftRuleset: clusterDNS の Service は coreDNSIP:53 へ固定 DNAT (endpoint DNAT なし)")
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
                (name: "dns", port: 53, targetPort: 53, proto: "UDP", nodePort: nil),
                (name: "dns-tcp", port: 53, targetPort: 53, proto: "TCP", nodePort: nil),
            ]
        )
        // kind 側 CoreDNS の EndpointSlice (vmnet 非到達、使われないことを確認)
        let kindCoreDNSSlice = makeEndpointSlice(
            namespace: "kube-system",
            name: "kube-dns-slice",
            uid: "slice-uid-dns",
            serviceName: "kube-dns",
            addresses: [["172.18.0.5"]],   // kind ノード側 IP
            ports: [(name: "dns", port: 53, proto: "UDP")]
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-dns": kubeDNSSvc],
            endpointSlices: ["slice-uid-dns": kindCoreDNSSlice]
        )

        // coreDNSIP:53 への固定 DNAT が UDP/TCP 両方生成されること(ct state new でゲート)
        // ADR-0016: clusterDNS 宛クエリは gatewayIP ではなく CoreDNS static pod (podSubnet.4) に転送する
        #expect(ruleset.contains("ip daddr 10.96.0.10 udp dport 53 ct state new dnat to 192.168.210.4:53"))
        #expect(ruleset.contains("ip daddr 10.96.0.10 tcp dport 53 ct state new dnat to 192.168.210.4:53"))
        // gatewayIP:53 へは転送しないこと
        #expect(!ruleset.contains("192.168.210.1:53"))
        // kind 側 endpoint IP (172.18.0.5) には DNAT しないこと
        #expect(!ruleset.contains("172.18.0.5"))
        // numgen も使わないこと
        #expect(!ruleset.contains("numgen"))
    }

    // MARK: RawEndpointSlice JSON decode

    @Test("RawEndpointSlice: endpoints=null の JSON でも decode できる (空配列として扱う)")
    func testDecodeEndpointsNull() throws {
        let json = """
        {
            "metadata": {"namespace": "default", "uid": "uid-1"},
            "addressType": "IPv4",
            "endpoints": null
        }
        """.data(using: .utf8)!
        let slice = try JSONDecoder().decode(RawEndpointSlice.self, from: json)
        #expect(slice.endpoints.isEmpty)
        #expect(slice.addressType == "IPv4")
    }

    @Test("RawEndpointSlice: endpoints フィールド省略でも decode できる (空配列として扱う)")
    func testDecodeEndpointsMissing() throws {
        let json = """
        {
            "metadata": {"namespace": "default", "uid": "uid-2"},
            "addressType": "IPv4"
        }
        """.data(using: .utf8)!
        let slice = try JSONDecoder().decode(RawEndpointSlice.self, from: json)
        #expect(slice.endpoints.isEmpty)
    }

    @Test("RawEndpointSlice: addresses=null の endpoint を含むリストでも decode できる")
    func testDecodeAddressesNull() throws {
        let json = """
        {
            "metadata": {"namespace": "default", "uid": "uid-3"},
            "addressType": "IPv4",
            "endpoints": [
                {"addresses": null, "conditions": {"ready": true}},
                {"addresses": ["10.0.0.5"], "conditions": {"ready": true}}
            ]
        }
        """.data(using: .utf8)!
        let slice = try JSONDecoder().decode(RawEndpointSlice.self, from: json)
        #expect(slice.endpoints.count == 2)
        // null addresses は空配列になること
        #expect(slice.endpoints[0].addresses.isEmpty)
        #expect(slice.endpoints[1].addresses == ["10.0.0.5"])
    }

    @Test("buildNftRuleset: endpoints=null の EndpointSlice を含む map でも crash せず DNAT 生成できる")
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
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
        )
        // endpoints が空の slice (null から decode された状態を再現)
        let emptySlice = RawEndpointSlice(
            metadata: RawEndpointSliceMeta(
                namespace: "default",
                uid: "slice-uid-empty",
                labels: ["kubernetes.io/service-name": "my-svc"]
            ),
            addressType: "IPv4",
            endpoints: []  // null→[]
        )
        // ready endpoint がある正常 slice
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

        // 正常 slice の endpoint で DNAT が生成されること(ct state new でゲート)
        #expect(ruleset.contains("ip daddr 10.96.1.50 tcp dport 80 ct state new dnat to 10.0.0.9:8080"))
    }

    @Test("buildNftRuleset: clusterDNS 以外の通常 Service は従来通り endpoint DNAT")
    func testNonClusterDNSUsesEndpointDNAT() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            clusterDNS: "10.96.0.10",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // 通常 Service (clusterIP != clusterDNS)
        let normalSvc = makeService(
            name: "my-svc",
            uid: "svc-uid-normal",
            clusterIP: "10.96.1.99",
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)]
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

        // 通常の endpoint DNAT が生成されること(ct state new でゲート)
        #expect(ruleset.contains("ip daddr 10.96.1.99 tcp dport 80 ct state new dnat to 10.0.0.7:8080"))
        // gatewayIP:53 は含まれないこと
        #expect(!ruleset.contains("192.168.210.1:53"))
    }

    // MARK: NodePort / LoadBalancer

    @Test("buildNftRuleset: NodePort Service → clusterIP DNAT + nodePort DNAT 両方生成")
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
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: 30080)],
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

        // clusterIP DNAT: 既存 ClusterIP ロジックと同様
        #expect(ruleset.contains("ip daddr 10.96.2.1 tcp dport 80 ct state new dnat to 10.0.0.10:8080"))
        // nodePort DNAT: fib daddr type local 条件付き(gateway VM 自身宛のみ DNAT)
        #expect(ruleset.contains("fib daddr type local tcp dport 30080 ct state new dnat to 10.0.0.10:8080"))
        // nodePort ルールに ip daddr が含まれないこと(gateway IP を固定しない)
        // fib daddr type local で各 gateway が自身の IP を動的に解決する
        let lines = ruleset.components(separatedBy: "\n")
        let nodePortLine = lines.first { $0.contains("dport 30080") }
        if let line = nodePortLine {
            #expect(!line.contains("ip daddr"), "nodePort ルールに ip daddr を含まないこと: \(line)")
            #expect(line.contains("fib daddr type local"), "nodePort ルールに fib daddr type local が含まれること: \(line)")
        }
    }

    @Test("buildNftRuleset: NodePort Service の nodePort が nil → nodePort ルールなし")
    func testNodePortNilSkipped() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // nodePort: nil の NodePort Service (apiserver による採番前の状態を模擬)
        let svc = makeService(
            name: "np-svc",
            uid: "svc-uid-np2",
            clusterIP: "10.96.2.2",
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)],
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

        // clusterIP DNAT は生成される
        #expect(ruleset.contains("ip daddr 10.96.2.2 tcp dport 80 ct state new dnat to 10.0.0.11:8080"))
        // nodePort ルールは生成されない(nodePort: nil → スキップ)
        #expect(!ruleset.contains("dport 0"))
    }

    @Test("buildNftRuleset: NodePort Service, 複数 endpoint → nodePort ルールも mark ベース round-robin")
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
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: 30083)],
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

        // nodePort mark ベース round-robin: N+1 ルール(fib daddr type local 条件付き)
        #expect(ruleset.contains("fib daddr type local tcp dport 30083 ct state new meta mark set numgen inc mod 2"))
        #expect(ruleset.contains("fib daddr type local tcp dport 30083 ct state new meta mark 0 dnat to 10.0.0.12:8080"))
        #expect(ruleset.contains("fib daddr type local tcp dport 30083 ct state new meta mark 1 dnat to 10.0.0.13:8080"))
    }

    @Test("buildNftRuleset: LoadBalancer Service → clusterIP + nodePort + VIP DNAT すべて生成")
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
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: 31080)],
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
        // 2. nodePort DNAT (fib daddr type local 条件付き)
        #expect(ruleset.contains("fib daddr type local tcp dport 31080 ct state new dnat to 10.0.0.20:8080"))
        let lines = ruleset.components(separatedBy: "\n")
        let nodePortLine = lines.first { $0.contains("dport 31080") }
        if let line = nodePortLine {
            #expect(!line.contains("ip daddr"), "nodePort ルールに ip daddr を含まないこと: \(line)")
            #expect(line.contains("fib daddr type local"), "nodePort ルールに fib daddr type local が含まれること: \(line)")
        }
        // 3. VIP DNAT
        #expect(ruleset.contains("ip daddr 192.168.210.200 tcp dport 80 ct state new dnat to 10.0.0.20:8080"))
    }

    @Test("buildNftRuleset: LoadBalancer Service で VIP status 未設定 → VIP DNAT なし(clusterIP + nodePort のみ)")
    func testLoadBalancerVIPStatusMissing() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // loadBalancerVIPs を省略 → status に VIP なし
        let svc = makeService(
            name: "lb-svc",
            uid: "svc-uid-lb2",
            clusterIP: "10.96.3.2",
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: 31082)],
            type: "LoadBalancer"
            // loadBalancerVIPs: [] がデフォルト → status に VIP セットされない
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

        // clusterIP DNAT は生成される
        #expect(ruleset.contains("ip daddr 10.96.3.2 tcp dport 80 ct state new dnat to 10.0.0.21:8080"))
        // nodePort DNAT は生成される(fib daddr type local 条件付き)
        #expect(ruleset.contains("fib daddr type local tcp dport 31082 ct state new dnat to 10.0.0.21:8080"))
        // VIP DNAT は生成されない(status 未設定 → スキップ、別担当が後から書き戻す)
        // LoadBalancerVIP プール(192.168.210.200-250)に合致する IP が含まれないことで確認
        let hasVIPDNAT = ruleset.components(separatedBy: "\n").contains { line in
            line.contains("ip daddr 192.168.210.2") && line.contains("dnat to")
        }
        #expect(!hasVIPDNAT, "VIP status 未設定時は VIP DNAT ルールが生成されないこと")
    }

    @Test("buildNftRuleset: LoadBalancer Service で VIP 複数 → 各 VIP にルール生成")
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
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: 31083)],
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

        // 各 VIP に DNAT ルールが生成されること
        #expect(ruleset.contains("ip daddr 192.168.210.201 tcp dport 80 ct state new dnat to 10.0.0.22:8080"))
        #expect(ruleset.contains("ip daddr 192.168.210.202 tcp dport 80 ct state new dnat to 10.0.0.22:8080"))
    }

    // MARK: fib daddr type local 回帰テスト

    @Test("buildNftRuleset: NodePort nodePort ルールに fib daddr type local が含まれる(Pod 外部接続横取り防止)")
    func testNodePortFibDaddrTypeLocal() async throws {
        // このテストは M24 レビューで発覚した「Pod が外部 IP の nodePort 帯ポートへ出ると
        // gateway VM がデフォルト GW であるため prerouting にヒットし endpoint に横取りされる」
        // バグの回帰テスト。fib daddr type local を外した場合に検知できる。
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
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: 30999)],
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

        // nodePort ルールに fib daddr type local が含まれること
        let lines = ruleset.components(separatedBy: "\n")
        let nodePortLine = lines.first { $0.contains("dport 30999") }
        #expect(nodePortLine != nil, "nodePort ルールが存在すること")
        if let line = nodePortLine {
            #expect(line.contains("fib daddr type local"), "外部接続横取り防止のため fib daddr type local が必要: \(line)")
            #expect(!line.contains("ip daddr"), "特定 IP に固定されていないこと(全 gateway で同一ルール): \(line)")
        }
        // clusterIP DNAT は fib 条件なし(変更対象外)
        #expect(ruleset.contains("ip daddr 10.96.4.1 tcp dport 80 ct state new dnat to 10.0.1.1:8080"))
    }

    @Test("buildNftRuleset: LoadBalancer nodePort ルールにも fib daddr type local が含まれる")
    func testLoadBalancerNodePortFibDaddrTypeLocal() async throws {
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
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: 31999)],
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

        // nodePort ルールに fib daddr type local が含まれること
        let lines = ruleset.components(separatedBy: "\n")
        let nodePortLine = lines.first { $0.contains("dport 31999") }
        if let line = nodePortLine {
            #expect(line.contains("fib daddr type local"), "LoadBalancer の nodePort ルールにも fib daddr type local が必要: \(line)")
        }
        // clusterIP DNAT と VIP DNAT は ip daddr 指定あり(変更対象外)
        #expect(ruleset.contains("ip daddr 10.96.4.2 tcp dport 80 ct state new dnat to 10.0.1.2:8080"))
        #expect(ruleset.contains("ip daddr 192.168.210.210 tcp dport 80 ct state new dnat to 10.0.1.2:8080"))
    }

    @Test("buildNftRuleset: ClusterIP + NodePort 同居で mark 番号が干渉しないこと")
    func testClusterIPAndNodePortMarkNoConflict() async throws {
        // ClusterIP Service と NodePort Service が同時に存在するとき、
        // それぞれの mark ベース round-robin ルールが互いの mark 値を参照しないことを確認する。
        // (mark は prerouting 内で per-rule に発行されるため、異なる daddr/dport 条件で分離される)
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // ClusterIP Service: 2 endpoint → mark ベース round-robin
        let clusterSvc = makeService(
            name: "cluster-svc",
            uid: "svc-uid-mark1",
            clusterIP: "10.96.5.1",
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP", nodePort: nil)],
            type: "ClusterIP"
        )
        let clusterSlice = makeEndpointSlice(
            name: "cluster-svc-slice",
            uid: "slice-uid-mark1",
            serviceName: "cluster-svc",
            addresses: [["10.0.2.1"], ["10.0.2.2"]],
            ports: [(name: "http", port: 8080, proto: "TCP")]
        )

        // NodePort Service: 2 endpoint → mark ベース round-robin
        let nodeSvc = makeService(
            name: "node-svc",
            uid: "svc-uid-mark2",
            clusterIP: "10.96.5.2",
            ports: [(name: "http", port: 80, targetPort: 9090, proto: "TCP", nodePort: 30500)],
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

        // ClusterIP の mark ルール: ip daddr 条件付き
        #expect(ruleset.contains("ip daddr 10.96.5.1 tcp dport 80 ct state new meta mark set numgen inc mod 2"))
        #expect(ruleset.contains("ip daddr 10.96.5.1 tcp dport 80 ct state new meta mark 0 dnat to 10.0.2.1:8080"))
        #expect(ruleset.contains("ip daddr 10.96.5.1 tcp dport 80 ct state new meta mark 1 dnat to 10.0.2.2:8080"))

        // NodePort の clusterIP 側 mark ルール: ip daddr 条件付き
        #expect(ruleset.contains("ip daddr 10.96.5.2 tcp dport 80 ct state new meta mark set numgen inc mod 2"))
        // NodePort の nodePort 側 mark ルール: fib daddr type local 条件付き
        #expect(ruleset.contains("fib daddr type local tcp dport 30500 ct state new meta mark set numgen inc mod 2"))
        #expect(ruleset.contains("fib daddr type local tcp dport 30500 ct state new meta mark 0 dnat to 10.0.2.3:9090"))
        #expect(ruleset.contains("fib daddr type local tcp dport 30500 ct state new meta mark 1 dnat to 10.0.2.4:9090"))

        // 各ルールが適切に daddr/dport で分離されており、互いの mark 値が独立していること:
        // clusterIP ルールに fib が混入しないこと
        let clusterMarkLine = ruleset.components(separatedBy: "\n").first { $0.contains("10.96.5.1") && $0.contains("mark 0 dnat") }
        if let line = clusterMarkLine {
            #expect(!line.contains("fib daddr type local"), "clusterIP ルールに fib が含まれないこと: \(line)")
        }
    }

    @Test("buildNftRuleset: targetPort named + EndpointSlice ports 無し → ルールが生成されない")
    func testNamedTargetPortWithNoSlicePorts() async throws {
        // targetPort が named string のとき、EndpointSlice に ports が無いと
        // resolveTargetPort は nil を返し、ルールがスキップされることを確認する。
        // (warning ログは検証しない。挙動の確認に留める)
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControls: [stub],
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // targetPort を named string "http" として Service を作成する。
        // makeService は IntOrString(integerLiteral:) を使うため、ここでは直接構築する。
        let svcPorts = [
            core.v1.ServicePort(
                name: "http",
                nodePort: nil,
                port: 80,
                protocol: "TCP",
                targetPort: IntOrString(stringLiteral: "http")   // named targetPort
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

        // EndpointSlice に ports を持たせない(ports: nil)
        let slice = RawEndpointSlice(
            metadata: RawEndpointSliceMeta(
                namespace: "default",
                uid: "slice-uid-named1",
                labels: ["kubernetes.io/service-name": "named-tp-svc"]
            ),
            addressType: "IPv4",
            endpoints: [RawEndpoint(addresses: ["10.0.3.1"], conditions: RawEndpointConditions(ready: true))],
            ports: nil   // ports 無し → resolveTargetPort が nil を返す
        )

        let ruleset = await reconciler.buildNftRuleset(
            services: ["svc-uid-named1": svc],
            endpointSlices: ["slice-uid-named1": slice]
        )

        // targetPort が解決できないため DNAT ルールが生成されないこと
        // (10.0.3.1 の endpoint は存在するが targetPort 不明でスキップ)
        #expect(!ruleset.contains("dnat to 10.0.3.1"), "named targetPort + ports 無し → ルールが生成されないこと")
        // table 骨格は残ること
        #expect(ruleset.contains("table ip kanata_proxy"))
    }
}
