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

    enum StubError: Error { case applyFailed }
}

// MARK: - Test Helpers

private func makeService(
    namespace: String = "default",
    name: String,
    uid: String,
    clusterIP: String,
    ports: [(name: String?, port: Int32, targetPort: Int32, proto: String)] = [],
    type: String = "ClusterIP"
) -> core.v1.Service {
    let svcPorts = ports.map { p in
        core.v1.ServicePort(
            name: p.name,
            port: p.port,
            protocol: p.proto,
            targetPort: IntOrString(integerLiteral: Int(p.targetPort))
        )
    }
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
        )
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
            gatewayControl: stub,
            gatewayIP: "192.168.210.1",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-1",
            clusterIP: "10.96.1.1",
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP")]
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
            gatewayControl: stub,
            gatewayIP: "192.168.210.1",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-2",
            clusterIP: "10.96.1.2",
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP")]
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
            gatewayControl: stub,
            gatewayIP: "192.168.210.1",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-3",
            clusterIP: "10.96.1.3",
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP")]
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
            gatewayControl: stub,
            gatewayIP: "192.168.210.1",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-4",
            clusterIP: "10.96.1.4",
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP")]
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

    @Test("buildNftRuleset: ClusterIP でない Service は除外")
    func testNonClusterIPExcluded() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControl: stub,
            gatewayIP: "192.168.210.1",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-5",
            clusterIP: "10.96.1.5",
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP")],
            type: "NodePort"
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

        // NodePort は除外: DNAT ルールなし
        #expect(!ruleset.contains("dnat to"))
    }

    @Test("buildNftRuleset: headless Service (clusterIP=None) は除外")
    func testHeadlessExcluded() async throws {
        let stub = StubGatewayControl()
        let reconciler = ProxyReconciler(
            gatewayControl: stub,
            gatewayIP: "192.168.210.1",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-6",
            clusterIP: "None",
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP")]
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
            gatewayControl: stub,
            gatewayIP: "192.168.210.1",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-7",
            clusterIP: "10.96.1.7",
            ports: [
                (name: "http", port: 80, targetPort: 8080, proto: "TCP"),
                (name: "metrics", port: 9090, targetPort: 9090, proto: "TCP"),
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
            gatewayControl: stub,
            gatewayIP: "192.168.210.1",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // UDP ポートのサポート確認。clusterDNS (10.96.0.10) 以外の IP を使う。
        let svc = makeService(
            name: "dns-svc",
            uid: "svc-uid-8",
            clusterIP: "10.96.0.20",
            ports: [(name: "dns", port: 53, targetPort: 5353, proto: "UDP")]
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
            gatewayControl: stub,
            gatewayIP: "192.168.210.1",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            namespace: "ns-a",
            name: "my-svc",
            uid: "svc-uid-9",
            clusterIP: "10.96.1.9",
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP")]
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
            gatewayControl: stub,
            gatewayIP: "192.168.210.1",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-10",
            clusterIP: "10.96.1.10",
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP")]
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
            gatewayControl: stub,
            gatewayIP: "192.168.210.1",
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
            gatewayControl: stub,
            gatewayIP: "192.168.210.1",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-11",
            clusterIP: "10.96.1.11",
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP")]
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
            gatewayControl: stub,
            gatewayIP: "192.168.210.1",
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
            gatewayControl: stub,
            gatewayIP: "192.168.210.1",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-13",
            clusterIP: "10.96.1.13",
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP")]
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
            gatewayControl: stub,
            gatewayIP: "192.168.210.1",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-14",
            clusterIP: "10.96.1.14",
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP")]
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
            gatewayControl: stub,
            clusterDNS: "10.96.0.10",
            gatewayIP: "192.168.210.1",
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
                (name: "dns", port: 53, targetPort: 53, proto: "UDP"),
                (name: "dns-tcp", port: 53, targetPort: 53, proto: "TCP"),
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
            gatewayControl: stub,
            gatewayIP: "192.168.210.1",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        let svc = makeService(
            name: "my-svc",
            uid: "svc-uid-null",
            clusterIP: "10.96.1.50",
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP")]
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
            gatewayControl: stub,
            clusterDNS: "10.96.0.10",
            gatewayIP: "192.168.210.1",
            coreDNSIP: "192.168.210.4",
            logger: Logger(label: "test.proxy")
        )

        // 通常 Service (clusterIP != clusterDNS)
        let normalSvc = makeService(
            name: "my-svc",
            uid: "svc-uid-normal",
            clusterIP: "10.96.1.99",
            ports: [(name: "http", port: 80, targetPort: 8080, proto: "TCP")]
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
}
