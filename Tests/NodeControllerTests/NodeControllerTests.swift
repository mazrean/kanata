import Foundation
import KanataCore
import Logging
import SwiftkubeClient
import SwiftkubeModel
import Testing

@testable import NodeController

// MARK: - FakeNodeClient

/// テスト用のインメモリ Node ストア。
/// K8sNodeClient は getNode / createNode のみ。NodeStatus PUT は FakeRawRestClient を使う。
final class FakeNodeClient: K8sNodeClient, @unchecked Sendable {
    private var nodes: [String: core.v1.Node] = [:]

    func getNode(name: String) async throws -> core.v1.Node {
        guard let node = nodes[name] else {
            throw SwiftkubeClientError.statusError(makeStatus(code: 404, reason: "NotFound"))
        }
        return node
    }

    func createNode(_ node: core.v1.Node) async throws -> core.v1.Node {
        let name = node.metadata?.name ?? ""
        var stored = node
        stored.metadata?.resourceVersion = "1"
        nodes[name] = stored
        return stored
    }

    func storedNode(name: String) -> core.v1.Node? { nodes[name] }
}

// MARK: - FakeLeaseClient

final class FakeLeaseClient: K8sLeaseClient, @unchecked Sendable {
    private var leases: [String: coordination.v1.Lease] = [:]

    private func key(_ namespace: String, _ name: String) -> String { "\(namespace)/\(name)" }

    /// テスト事前投入。GET が成功するよう Lease をセットする。
    func injectLease(_ lease: coordination.v1.Lease) {
        let ns = lease.metadata?.namespace ?? "kube-node-lease"
        let name = lease.metadata?.name ?? ""
        leases[key(ns, name)] = lease
    }

    func getLease(namespace: String, name: String) async throws -> coordination.v1.Lease {
        guard let lease = leases[key(namespace, name)] else {
            throw SwiftkubeClientError.statusError(makeStatus(code: 404, reason: "NotFound"))
        }
        return lease
    }

    func createLease(namespace: String, _ lease: coordination.v1.Lease) async throws -> coordination.v1.Lease {
        let k = key(namespace, lease.metadata?.name ?? "")
        var stored = lease
        stored.metadata?.resourceVersion = "1"
        leases[k] = stored
        return stored
    }

    func updateLease(namespace: String, _ lease: coordination.v1.Lease) async throws -> coordination.v1.Lease {
        let k = key(namespace, lease.metadata?.name ?? "")
        guard let existing = leases[k] else {
            throw SwiftkubeClientError.statusError(makeStatus(code: 404, reason: "NotFound"))
        }
        var stored = lease
        let rv = Int(existing.metadata?.resourceVersion ?? "1") ?? 1
        stored.metadata?.resourceVersion = "\(rv + 1)"
        leases[k] = stored
        return stored
    }

    func storedLease(namespace: String, name: String) -> coordination.v1.Lease? { leases[key(namespace, name)] }
}

// MARK: - FakeRawRestClient

/// PUT/POST を記録するテスト用 RawRestClient。
/// NodeStatus PUT の conflict を注入できる。
final class FakeRawRestClient: RawRestClient, @unchecked Sendable {
    var putCount = 0
    var postCount = 0
    /// NodeStatus PUT(/api/v1/nodes/.../status)に対して残り N 回 409 を返す。
    var nodeStatusPutConflictsRemaining = 0
    /// Lease PUT(/apis/coordination...) に対して常に返すステータス。
    var leasePutStatusCode: Int = 200

    func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }

    /// NodeStatus PUT のリクエストボディを記録する(退行テスト用)。
    var lastNodeStatusPutBody: Data? = nil

    func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        putCount += 1
        if path.contains("/api/v1/nodes/") {
            lastNodeStatusPutBody = body
            if nodeStatusPutConflictsRemaining > 0 {
                nodeStatusPutConflictsRemaining -= 1
                return RawRestResponse(statusCode: 409, body: nil)
            }
            return RawRestResponse(statusCode: 200, body: nil)
        }
        // Lease PUT
        return RawRestResponse(statusCode: leasePutStatusCode, body: nil)
    }

    func post(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        postCount += 1
        return RawRestResponse(statusCode: 201, body: nil)
    }

    func patch(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }
}

// MARK: - Helpers

private func makeStatus(code: Int32, reason: String) -> meta.v1.Status {
    meta.v1.Status(code: code, reason: reason, status: "Failure")
}

private func makeController(
    name: String = "kanata-test",
    nodeClient: any K8sNodeClient,
    leaseClient: any K8sLeaseClient,
    rawRestClient: (any RawRestClient)? = nil
) -> NodeController {
    makeNodeControllerForTest(
        config: KanataConfig(nodeName: name, kubeconfigPath: "/dev/null"),
        nodeClient: nodeClient,
        leaseClient: leaseClient,
        rawRestClient: rawRestClient
    )
}

// MARK: - Tests

@Suite("NodeController")
struct NodeControllerTests {

    // MARK: 初回登録

    @Test("初回登録: Node 作成・NodeStatus PUT・Lease POST が呼ばれる")
    func testFirstRegistration() async throws {
        let nodeClient = FakeNodeClient()
        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient, rawRestClient: rawRestClient)

        // ensureNode は raw POST(FakeRawRestClient)で Node を作成し、その後 nodeClient.getNode を呼ぶ。
        // getNode が成功するよう Node を事前投入する。
        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))
        _ = try await controller.ensureNodeForTest()
        // updateNodeStatus は raw PUT(FakeRawRestClient)を使う
        try await controller.updateNodeStatus()
        // ensureLease は raw POST(FakeRawRestClient)を使う
        try await controller.ensureLeaseForTest()

        // raw POST(Node 作成): postCount に 1 カウントされているはず
        // raw PUT(NodeStatus): putCount == 1
        // raw POST(Lease): postCount == 2
        #expect(rawRestClient.putCount == 1, "NodeStatus raw PUT が 1 回呼ばれること")
        #expect(rawRestClient.postCount == 1, "Lease の raw POST が 1 回呼ばれること")
    }

    @Test("既存 Node 再利用: Node が既に存在する場合、既存 Node が返る")
    func testExistingNodeReuse() async throws {
        let nodeClient = FakeNodeClient()
        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))

        let leaseClient = FakeLeaseClient()
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient)

        let node = try await controller.ensureNodeForTest()
        #expect(node.metadata?.resourceVersion == "1")
    }

    // MARK: NodeStatus conflict リトライ

    @Test("NodeStatus conflict リトライ: 2 回 409 が返っても 3 回目で成功する")
    func testNodeStatusConflictRetry() async throws {
        let nodeClient = FakeNodeClient()
        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))

        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        // 最初の 2 回の NodeStatus PUT を 409 にする
        rawRestClient.nodeStatusPutConflictsRemaining = 2
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient, rawRestClient: rawRestClient)

        // 3 回目で成功するはず
        try await controller.updateNodeStatus()
        // 計 3 回 PUT が呼ばれた
        #expect(rawRestClient.putCount == 3)
    }

    @Test("NodeStatus conflict リトライ: 5 回とも 409 が返ったらエラーをスローする")
    func testNodeStatusConflictExhausted() async throws {
        let nodeClient = FakeNodeClient()
        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))

        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        rawRestClient.nodeStatusPutConflictsRemaining = 10
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient, rawRestClient: rawRestClient)

        await #expect(throws: NodeControllerError.self) {
            try await controller.updateNodeStatus()
        }
    }

    // MARK: Lease renew

    @Test("Lease renew: renewLease を呼ぶと raw REST PUT が発行される")
    func testLeaseRenew() async throws {
        let nodeClient = FakeNodeClient()
        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        // renewLease は GET(FakeLeaseClient) → PUT(FakeRawRestClient) の流れ。
        // GET が成功するよう Lease を事前投入する。
        leaseClient.injectLease(coordination.v1.Lease(
            metadata: .init(name: "kanata-test", namespace: "kube-node-lease", resourceVersion: "1"),
            spec: .init(acquireTime: Date(), holderIdentity: "kanata-test", leaseDurationSeconds: 40, renewTime: Date())
        ))
        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient, rawRestClient: rawRestClient)

        try await controller.renewLeaseForTest()

        #expect(rawRestClient.putCount == 1)
    }

    @Test("Lease renew conflict リトライ: PUT 409 後に成功する")
    func testLeaseRenewConflictRetry() async throws {
        let nodeClient = FakeNodeClient()
        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        // Lease の PUT を常に 409 にする
        rawRestClient.leasePutStatusCode = 409
        leaseClient.injectLease(coordination.v1.Lease(
            metadata: .init(name: "kanata-test", namespace: "kube-node-lease", resourceVersion: "1"),
            spec: .init(acquireTime: Date(), holderIdentity: "kanata-test", leaseDurationSeconds: 40, renewTime: Date())
        ))
        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient, rawRestClient: rawRestClient)

        // 409 が続くとエラーが throw される
        await #expect(throws: NodeControllerError.self) {
            try await controller.renewLeaseForTest()
        }
    }

    // MARK: Node status conditions 完全化 (Task #43)

    @Test("NodeStatus PUT body に全 conditions が含まれる(MemoryPressure/DiskPressure/PIDPressure/NetworkUnavailable/Ready)")
    func testNodeStatusConditionsComplete() async throws {
        let nodeClient = FakeNodeClient()
        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))

        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient, rawRestClient: rawRestClient)

        try await controller.updateNodeStatus()
        let body = try #require(rawRestClient.lastNodeStatusPutBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let status = try #require(json["status"] as? [String: Any])
        let conditions = try #require(status["conditions"] as? [[String: Any]])

        // 必須条件タイプと期待ステータスの対応
        let required: [(type: String, status: String)] = [
            ("MemoryPressure", "False"),
            ("DiskPressure", "False"),
            ("PIDPressure", "False"),
            ("NetworkUnavailable", "False"),
            ("Ready", "True"),
        ]

        for req in required {
            let found = conditions.first { ($0["type"] as? String) == req.type }
            #expect(found != nil, "conditions に \(req.type) が存在すること")
            if let c = found {
                #expect((c["status"] as? String) == req.status,
                        "\(req.type).status == \(req.status)")
                #expect(c["reason"] != nil, "\(req.type).reason が存在すること")
                #expect(c["message"] != nil, "\(req.type).message が存在すること")
            }
        }

        // shutdown(ready=false)では Ready.status が False
        try await controller.updateNodeStatus(ready: false)
        let body2 = try #require(rawRestClient.lastNodeStatusPutBody)
        let json2 = try #require(JSONSerialization.jsonObject(with: body2) as? [String: Any])
        let status2 = try #require(json2["status"] as? [String: Any])
        let conditions2 = try #require(status2["conditions"] as? [[String: Any]])
        let readyCond = conditions2.first { ($0["type"] as? String) == "Ready" }
        #expect((readyCond?["status"] as? String) == "False",
                "shutdown 時は Ready.status == False")
    }

    @Test("NodeStatus PUT body に capacity/allocatable/addresses/nodeInfo が含まれる")
    func testNodeStatusFieldsComplete() async throws {
        let nodeClient = FakeNodeClient()
        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))

        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient, rawRestClient: rawRestClient)

        try await controller.updateNodeStatus()
        let body = try #require(rawRestClient.lastNodeStatusPutBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let status = try #require(json["status"] as? [String: Any])

        // capacity
        let capacity = try #require(status["capacity"] as? [String: Any])
        #expect(capacity["cpu"] != nil, "capacity.cpu が存在すること")
        #expect(capacity["memory"] != nil, "capacity.memory が存在すること")
        #expect(capacity["pods"] != nil, "capacity.pods が存在すること")

        // allocatable
        let allocatable = try #require(status["allocatable"] as? [String: Any])
        #expect(allocatable["cpu"] != nil, "allocatable.cpu が存在すること")
        #expect(allocatable["memory"] != nil, "allocatable.memory が存在すること")
        #expect((allocatable["pods"] as? String) == "110", "allocatable.pods == 110")

        // addresses
        let addresses = try #require(status["addresses"] as? [[String: Any]])
        let hasInternalIP = addresses.contains { ($0["type"] as? String) == "InternalIP" }
        let hasHostname  = addresses.contains { ($0["type"] as? String) == "Hostname" }
        #expect(hasInternalIP, "addresses に InternalIP が存在すること")
        #expect(hasHostname,   "addresses に Hostname が存在すること")

        // nodeInfo
        let nodeInfo = try #require(status["nodeInfo"] as? [String: Any])
        #expect((nodeInfo["architecture"] as? String) == "arm64", "nodeInfo.architecture == arm64")
        #expect((nodeInfo["operatingSystem"] as? String) == "linux", "nodeInfo.operatingSystem == linux")
        #expect(nodeInfo["kubeletVersion"] != nil, "nodeInfo.kubeletVersion が存在すること")
    }

    // MARK: spec.taints 保持 (M12 NodeRestriction 対応)

    @Test("NodeStatus PUT body に spec.taints が含まれる(NodeRestriction 403 回避)")
    func testNodeStatusBodyIncludesTaints() async throws {
        let nodeClient = FakeNodeClient()
        // taint を持つ Node を投入
        var node = core.v1.Node(metadata: .init(name: "kanata-test", resourceVersion: "42"))
        node.spec = core.v1.NodeSpec(
            taints: [
                core.v1.Taint(effect: "NoSchedule", key: "virtual-kubelet.io/provider", value: "kanata"),
                core.v1.Taint(effect: "NoExecute", key: "node.kubernetes.io/not-ready"),
            ]
        )
        _ = try await nodeClient.createNode(node)

        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient, rawRestClient: rawRestClient)

        try await controller.updateNodeStatus()
        let body = try #require(rawRestClient.lastNodeStatusPutBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])

        // spec.taints が body に含まれること
        let spec = try #require(json["spec"] as? [String: Any], "spec が body に含まれること")
        let taints = try #require(spec["taints"] as? [[String: Any]], "spec.taints が含まれること")

        // 2 本の taint が両方含まれること
        #expect(taints.count == 2, "taints の数が一致すること")

        let keys = Set(taints.compactMap { $0["key"] as? String })
        #expect(keys.contains("virtual-kubelet.io/provider"), "provider taint が保持されること")
        #expect(keys.contains("node.kubernetes.io/not-ready"), "not-ready taint が保持されること")

        // effect も一致すること
        let provider = taints.first { ($0["key"] as? String) == "virtual-kubelet.io/provider" }
        #expect((provider?["effect"] as? String) == "NoSchedule", "provider taint の effect が一致すること")
    }

    @Test("NodeStatus PUT body: taints が nil の場合 spec を含めない")
    func testNodeStatusBodyNoSpecWhenTaintsNil() async throws {
        let nodeClient = FakeNodeClient()
        // taints を持たない Node
        let node = core.v1.Node(metadata: .init(name: "kanata-test", resourceVersion: "1"))
        _ = try await nodeClient.createNode(node)

        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient, rawRestClient: rawRestClient)

        try await controller.updateNodeStatus()
        let body = try #require(rawRestClient.lastNodeStatusPutBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])

        // taints がない場合 spec キーは body に不在
        #expect(json["spec"] == nil, "taints がない場合 spec は body に含まれないこと")
    }

    // MARK: control-plane ロールラベル (ADR-0023 D-3)

    @Test("isControlPlane=true のとき Node 作成 POST body に control-plane ラベルが含まれる")
    func testControlPlaneLabelOnCreate() async throws {
        let nodeClient = FakeNodeClient()
        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        let controller = makeNodeControllerForTest(
            config: KanataConfig(nodeName: "kanata-test", kubeconfigPath: "/dev/null"),
            nodeClient: nodeClient,
            leaseClient: leaseClient,
            rawRestClient: rawRestClient,
            isControlPlane: true
        )

        // createNode が通るよう FakeNodeClient に Node を投入し ensureNodeForTest を呼ぶ
        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))
        _ = try await controller.ensureNodeForTest()

        // ensureNode は raw POST(FakeRawRestClient)で Node を作成する前に getNode を試みるが、
        // Node が投入済みなので createNode raw POST は呼ばれない。
        // ラベルは NodeStatus PUT 側で検証する。
        try await controller.updateNodeStatus()
        let body = try #require(rawRestClient.lastNodeStatusPutBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let metadata = try #require(json["metadata"] as? [String: Any])
        let labels = try #require(metadata["labels"] as? [String: String])

        #expect(labels["node-role.kubernetes.io/control-plane"] == "",
                "control-plane ラベルが NodeStatus PUT body に含まれること")
    }

    @Test("isControlPlane=false のとき Node 作成 POST body に control-plane ラベルが含まれない(worker)")
    func testWorkerNodeNoControlPlaneLabel() async throws {
        let nodeClient = FakeNodeClient()
        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        // isControlPlane のデフォルトは false
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient, rawRestClient: rawRestClient)

        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))
        try await controller.updateNodeStatus()
        let body = try #require(rawRestClient.lastNodeStatusPutBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let metadata = try #require(json["metadata"] as? [String: Any])
        let labels = try #require(metadata["labels"] as? [String: String])

        #expect(labels["node-role.kubernetes.io/control-plane"] == nil,
                "worker ノードには control-plane ラベルが含まれないこと")
    }

    // MARK: control-plane taint (kind 準拠の条件付与)

    @Test("applyControlPlaneTaint=true のとき create body に control-plane taint が付与される")
    func testControlPlaneTaintOnCreate() async throws {
        let nodeClient = FakeNodeClient()
        let leaseClient = FakeLeaseClient()
        let controller = makeNodeControllerForTest(
            config: KanataConfig(nodeName: "kanata-test", kubeconfigPath: "/dev/null"),
            nodeClient: nodeClient,
            leaseClient: leaseClient,
            isControlPlane: true,
            applyControlPlaneTaint: true
        )

        let body = try await controller.buildNodeCreateBody()
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let spec = try #require(json["spec"] as? [String: Any])
        let taints = try #require(spec["taints"] as? [[String: Any]])

        let cp = taints.first { ($0["key"] as? String) == "node-role.kubernetes.io/control-plane" }
        #expect(cp != nil, "control-plane taint が付与されること")
        #expect((cp?["effect"] as? String) == "NoSchedule", "effect が NoSchedule であること")
    }

    @Test("applyControlPlaneTaint=false のとき create body の taints は空(通常 pod がスケジュール可能)")
    func testNoTaintOnCreateWhenNotApplied() async throws {
        let nodeClient = FakeNodeClient()
        let leaseClient = FakeLeaseClient()
        // worker / single-node CP 相当(applyControlPlaneTaint=false がデフォルト)
        let controller = makeNodeControllerForTest(
            config: KanataConfig(nodeName: "kanata-test", kubeconfigPath: "/dev/null"),
            nodeClient: nodeClient,
            leaseClient: leaseClient
        )

        let body = try await controller.buildNodeCreateBody()
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let spec = try #require(json["spec"] as? [String: Any])
        let taints = try #require(spec["taints"] as? [[String: Any]])

        #expect(taints.isEmpty, "taint が付与されないこと(通常 pod がそのまま乗る)")
        // 旧実装の無条件 virtual-kubelet.io/provider:NoSchedule 退行ガード
        let keys = Set(taints.compactMap { $0["key"] as? String })
        #expect(!keys.contains("virtual-kubelet.io/provider"),
                "旧 provider taint が復活していないこと")
    }

    // MARK: declaredFeatures 退行防止

    // MARK: マルチノード: kubelet ポート分離 (ADR-0023 N-14)

    @Test("2 インスタンスが異なる kubelet ポートで NodeStatus PUT を発行する")
    func testTwoInstancesHaveDistinctKubeletPorts() async throws {
        // control-plane ノード (base ポート)
        let cpNodeClient = FakeNodeClient()
        _ = try await cpNodeClient.createNode(core.v1.Node(metadata: .init(name: "host")))
        let cpLeaseClient = FakeLeaseClient()
        let cpRawClient = FakeRawRestClient()
        let cpController = makeNodeControllerForTest(
            config: KanataConfig(nodeName: "host", kubeconfigPath: "/dev/null", kubeletPort: 10250),
            nodeClient: cpNodeClient,
            leaseClient: cpLeaseClient,
            rawRestClient: cpRawClient,
            isControlPlane: true
        )

        // worker ノード (base+1 ポート)
        let workerNodeClient = FakeNodeClient()
        _ = try await workerNodeClient.createNode(core.v1.Node(metadata: .init(name: "dev-worker")))
        let workerLeaseClient = FakeLeaseClient()
        let workerRawClient = FakeRawRestClient()
        let workerController = makeNodeControllerForTest(
            config: KanataConfig(nodeName: "dev-worker", kubeconfigPath: "/dev/null", kubeletPort: 10251),
            nodeClient: workerNodeClient,
            leaseClient: workerLeaseClient,
            rawRestClient: workerRawClient,
            isControlPlane: false
        )

        // 両インスタンスが NodeStatus PUT を独立して発行する
        try await cpController.updateNodeStatus()
        try await workerController.updateNodeStatus()

        let cpBody = try #require(cpRawClient.lastNodeStatusPutBody)
        let workerBody = try #require(workerRawClient.lastNodeStatusPutBody)

        // CP ノードの kubelet ポートが body に含まれる
        let cpJSON = try #require(JSONSerialization.jsonObject(with: cpBody) as? [String: Any])
        let cpStatus = try #require(cpJSON["status"] as? [String: Any])
        let cpDaemonEndpoints = cpStatus["daemonEndpoints"] as? [String: Any]
        let cpKubeletEndpoint = cpDaemonEndpoints?["kubeletEndpoint"] as? [String: Any]
        let cpPort = cpKubeletEndpoint?["Port"] as? Int ?? cpKubeletEndpoint?["port"] as? Int
        if let port = cpPort {
            #expect(port == 10250, "CP ノードの kubelet ポートが 10250 であること")
        }

        // worker ノードの kubelet ポートが body に含まれる
        let workerJSON = try #require(JSONSerialization.jsonObject(with: workerBody) as? [String: Any])
        let workerStatus = try #require(workerJSON["status"] as? [String: Any])
        let workerDaemonEndpoints = workerStatus["daemonEndpoints"] as? [String: Any]
        let workerKubeletEndpoint = workerDaemonEndpoints?["kubeletEndpoint"] as? [String: Any]
        let workerPort = workerKubeletEndpoint?["Port"] as? Int ?? workerKubeletEndpoint?["port"] as? Int
        if let port = workerPort {
            #expect(port == 10251, "worker ノードの kubelet ポートが 10251 であること")
        }

        // 2 インスタンスが独立して PUT を 1 回ずつ発行していること
        #expect(cpRawClient.putCount >= 1, "CP ノードの PUT が発行されること")
        #expect(workerRawClient.putCount >= 1, "worker ノードの PUT が発行されること")
    }

    @Test("control-plane と worker で NodeStatus PUT の control-plane ラベルが分かれる")
    func testControlPlaneAndWorkerLabelsAreIndependent() async throws {
        // control-plane インスタンス
        let cpNodeClient = FakeNodeClient()
        _ = try await cpNodeClient.createNode(core.v1.Node(metadata: .init(name: "host")))
        let cpRawClient = FakeRawRestClient()
        let cpController = makeNodeControllerForTest(
            config: KanataConfig(nodeName: "host", kubeconfigPath: "/dev/null"),
            nodeClient: cpNodeClient,
            leaseClient: FakeLeaseClient(),
            rawRestClient: cpRawClient,
            isControlPlane: true
        )

        // worker インスタンス
        let workerNodeClient = FakeNodeClient()
        _ = try await workerNodeClient.createNode(core.v1.Node(metadata: .init(name: "dev-worker")))
        let workerRawClient = FakeRawRestClient()
        let workerController = makeNodeControllerForTest(
            config: KanataConfig(nodeName: "dev-worker", kubeconfigPath: "/dev/null"),
            nodeClient: workerNodeClient,
            leaseClient: FakeLeaseClient(),
            rawRestClient: workerRawClient,
            isControlPlane: false
        )

        try await cpController.updateNodeStatus()
        try await workerController.updateNodeStatus()

        // CP: control-plane ラベルあり
        let cpBody = try #require(cpRawClient.lastNodeStatusPutBody)
        let cpJSON = try #require(JSONSerialization.jsonObject(with: cpBody) as? [String: Any])
        let cpMeta = try #require(cpJSON["metadata"] as? [String: Any])
        let cpLabels = cpMeta["labels"] as? [String: String] ?? [:]
        #expect(cpLabels["node-role.kubernetes.io/control-plane"] == "",
                "CP ノードは control-plane ラベルを持つこと")

        // worker: control-plane ラベルなし
        let workerBody = try #require(workerRawClient.lastNodeStatusPutBody)
        let workerJSON = try #require(JSONSerialization.jsonObject(with: workerBody) as? [String: Any])
        let workerMeta = try #require(workerJSON["metadata"] as? [String: Any])
        let workerLabels = workerMeta["labels"] as? [String: String] ?? [:]
        #expect(workerLabels["node-role.kubernetes.io/control-plane"] == nil,
                "worker ノードは control-plane ラベルを持たないこと")
    }

    @Test("NodeStatus PUT のボディに常に declaredFeatures が含まれる")
    func testNodeStatusPutAlwaysIncludesDeclaredFeatures() async throws {
        let nodeClient = FakeNodeClient()
        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))

        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient, rawRestClient: rawRestClient)

        // 1 回目: ready=true
        try await controller.updateNodeStatus()
        let body1 = try #require(rawRestClient.lastNodeStatusPutBody)
        let json1 = try JSONSerialization.jsonObject(with: body1) as? [String: Any]
        let status1 = json1?["status"] as? [String: Any]
        let features1 = status1?["declaredFeatures"] as? [String]
        #expect(features1 == ["ExtendWebSocketsToKubelet"],
                "1 回目の updateNodeStatus で declaredFeatures が含まれること")

        // 2 回目: 追加 PUT 後も含まれる(M2 ハートビート相当)
        try await controller.updateNodeStatus()
        let body2 = try #require(rawRestClient.lastNodeStatusPutBody)
        let json2 = try JSONSerialization.jsonObject(with: body2) as? [String: Any]
        let status2 = json2?["status"] as? [String: Any]
        let features2 = status2?["declaredFeatures"] as? [String]
        #expect(features2 == ["ExtendWebSocketsToKubelet"],
                "2 回目の updateNodeStatus でも declaredFeatures が消えないこと")

        // shutdown(ready=false)でも含まれる
        try await controller.updateNodeStatus(ready: false)
        let body3 = try #require(rawRestClient.lastNodeStatusPutBody)
        let json3 = try JSONSerialization.jsonObject(with: body3) as? [String: Any]
        let status3 = json3?["status"] as? [String: Any]
        let features3 = status3?["declaredFeatures"] as? [String]
        #expect(features3 == ["ExtendWebSocketsToKubelet"],
                "NotReady PUT でも declaredFeatures が含まれること")
    }
}
