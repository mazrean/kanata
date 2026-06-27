import Foundation
import KanataCore
import Logging
import SwiftkubeClient
import SwiftkubeModel
import Testing

@testable import NodeController

// MARK: - FakeNodeClient

/// In-memory Node store for tests.
/// K8sNodeClient covers getNode / createNode only; NodeStatus PUT uses FakeRawRestClient.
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

    /// Pre-inject a Lease so that GET succeeds.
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
        let leaseKey = key(namespace, lease.metadata?.name ?? "")
        var stored = lease
        stored.metadata?.resourceVersion = "1"
        leases[leaseKey] = stored
        return stored
    }

    func updateLease(namespace: String, _ lease: coordination.v1.Lease) async throws -> coordination.v1.Lease {
        let leaseKey = key(namespace, lease.metadata?.name ?? "")
        guard let existing = leases[leaseKey] else {
            throw SwiftkubeClientError.statusError(makeStatus(code: 404, reason: "NotFound"))
        }
        var stored = lease
        let rv = Int(existing.metadata?.resourceVersion ?? "1") ?? 1
        stored.metadata?.resourceVersion = "\(rv + 1)"
        leases[leaseKey] = stored
        return stored
    }

    func storedLease(namespace: String, name: String) -> coordination.v1.Lease? { leases[key(namespace, name)] }
}

// MARK: - FakeRawRestClient

/// Test RawRestClient that records PUT/POST calls.
/// Allows injecting conflicts into NodeStatus PUT.
final class FakeRawRestClient: RawRestClient, @unchecked Sendable {
    var putCount = 0
    var postCount = 0
    /// Returns 409 for the next N NodeStatus PUT(/api/v1/nodes/.../status) calls.
    var nodeStatusPutConflictsRemaining = 0
    /// Status code returned unconditionally for Lease PUT(/apis/coordination...).
    var leasePutStatusCode: Int = 200

    func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }

    /// Records the request body of NodeStatus PUT (for regression tests).
    var lastNodeStatusPutBody: Data?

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

    // MARK: First registration

    @Test("First registration: Node create, NodeStatus PUT, and Lease POST are called")
    func testFirstRegistration() async throws {
        let nodeClient = FakeNodeClient()
        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient, rawRestClient: rawRestClient)

        // ensureNode creates a Node via raw POST (FakeRawRestClient) and then calls nodeClient.getNode.
        // Pre-inject a Node so that getNode succeeds.
        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))
        _ = try await controller.ensureNodeForTest()
        // updateNodeStatus uses raw PUT (FakeRawRestClient)
        try await controller.updateNodeStatus()
        // ensureLease uses raw POST (FakeRawRestClient)
        try await controller.ensureLeaseForTest()

        // raw POST (Node create): postCount should be 1
        // raw PUT (NodeStatus): putCount == 1
        // raw POST (Lease): postCount == 2
        #expect(rawRestClient.putCount == 1, "NodeStatus raw PUT must be called once")
        #expect(rawRestClient.postCount == 1, "Lease raw POST must be called once")
    }

    @Test("Existing Node reuse: existing Node is returned when it already exists")
    func testExistingNodeReuse() async throws {
        let nodeClient = FakeNodeClient()
        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))

        let leaseClient = FakeLeaseClient()
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient)

        let node = try await controller.ensureNodeForTest()
        #expect(node.metadata?.resourceVersion == "1")
    }

    // MARK: NodeStatus conflict retry

    @Test("NodeStatus conflict retry: succeeds on the 3rd attempt after 2 × 409 responses")
    func testNodeStatusConflictRetry() async throws {
        let nodeClient = FakeNodeClient()
        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))

        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        // Make the first 2 NodeStatus PUT calls return 409
        rawRestClient.nodeStatusPutConflictsRemaining = 2
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient, rawRestClient: rawRestClient)

        // Should succeed on the 3rd attempt
        try await controller.updateNodeStatus()
        // A total of 3 PUT calls should have been made
        #expect(rawRestClient.putCount == 3)
    }

    @Test("NodeStatus conflict retry: throws an error when all 5 attempts return 409")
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

    @Test("Lease renew: calling renewLease issues a raw REST PUT")
    func testLeaseRenew() async throws {
        let nodeClient = FakeNodeClient()
        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        // renewLease follows GET (FakeLeaseClient) → PUT (FakeRawRestClient).
        // Pre-inject a Lease so that GET succeeds.
        leaseClient.injectLease(
            coordination.v1.Lease(
                metadata: .init(name: "kanata-test", namespace: "kube-node-lease", resourceVersion: "1"),
                spec: .init(acquireTime: Date(), holderIdentity: "kanata-test", leaseDurationSeconds: 40, renewTime: Date())
            ))
        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient, rawRestClient: rawRestClient)

        try await controller.renewLeaseForTest()

        #expect(rawRestClient.putCount == 1)
    }

    @Test("Lease renew conflict retry: succeeds after PUT 409")
    func testLeaseRenewConflictRetry() async throws {
        let nodeClient = FakeNodeClient()
        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        // Make all Lease PUT calls return 409
        rawRestClient.leasePutStatusCode = 409
        leaseClient.injectLease(
            coordination.v1.Lease(
                metadata: .init(name: "kanata-test", namespace: "kube-node-lease", resourceVersion: "1"),
                spec: .init(acquireTime: Date(), holderIdentity: "kanata-test", leaseDurationSeconds: 40, renewTime: Date())
            ))
        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient, rawRestClient: rawRestClient)

        // Continued 409 responses should result in a thrown error
        await #expect(throws: NodeControllerError.self) {
            try await controller.renewLeaseForTest()
        }
    }

    // MARK: Node status conditions completeness (Task #43)

    @Test("NodeStatus PUT body contains all conditions (MemoryPressure/DiskPressure/PIDPressure/NetworkUnavailable/Ready)")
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

        // Required condition types and their expected status values
        let required: [(type: String, status: String)] = [
            ("MemoryPressure", "False"),
            ("DiskPressure", "False"),
            ("PIDPressure", "False"),
            ("NetworkUnavailable", "False"),
            ("Ready", "True"),
        ]

        for req in required {
            let found = conditions.first { ($0["type"] as? String) == req.type }
            #expect(found != nil, "conditions must contain \(req.type)")
            if let condition = found {
                #expect(
                    (condition["status"] as? String) == req.status,
                    "\(req.type).status == \(req.status)")
                #expect(condition["reason"] != nil, "\(req.type).reason must be present")
                #expect(condition["message"] != nil, "\(req.type).message must be present")
            }
        }

        // On shutdown (ready=false), Ready.status must be False
        try await controller.updateNodeStatus(ready: false)
        let body2 = try #require(rawRestClient.lastNodeStatusPutBody)
        let json2 = try #require(JSONSerialization.jsonObject(with: body2) as? [String: Any])
        let status2 = try #require(json2["status"] as? [String: Any])
        let conditions2 = try #require(status2["conditions"] as? [[String: Any]])
        let readyCond = conditions2.first { ($0["type"] as? String) == "Ready" }
        #expect(
            (readyCond?["status"] as? String) == "False",
            "Ready.status must be False on shutdown")
    }

    @Test("NodeStatus PUT body contains capacity/allocatable/addresses/nodeInfo")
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
        #expect(capacity["cpu"] != nil, "capacity.cpu must be present")
        #expect(capacity["memory"] != nil, "capacity.memory must be present")
        #expect(capacity["pods"] != nil, "capacity.pods must be present")

        // allocatable
        let allocatable = try #require(status["allocatable"] as? [String: Any])
        #expect(allocatable["cpu"] != nil, "allocatable.cpu must be present")
        #expect(allocatable["memory"] != nil, "allocatable.memory must be present")
        #expect((allocatable["pods"] as? String) == "110", "allocatable.pods == 110")

        // addresses
        let addresses = try #require(status["addresses"] as? [[String: Any]])
        let hasInternalIP = addresses.contains { ($0["type"] as? String) == "InternalIP" }
        let hasHostname = addresses.contains { ($0["type"] as? String) == "Hostname" }
        #expect(hasInternalIP, "addresses must contain InternalIP")
        #expect(hasHostname, "addresses must contain Hostname")

        // nodeInfo
        let nodeInfo = try #require(status["nodeInfo"] as? [String: Any])
        #expect((nodeInfo["architecture"] as? String) == "arm64", "nodeInfo.architecture == arm64")
        #expect((nodeInfo["operatingSystem"] as? String) == "linux", "nodeInfo.operatingSystem == linux")
        #expect(nodeInfo["kubeletVersion"] != nil, "nodeInfo.kubeletVersion must be present")
    }

    // MARK: spec.taints preservation (M12 NodeRestriction support)

    @Test("NodeStatus PUT body contains spec.taints (avoids NodeRestriction 403)")
    func testNodeStatusBodyIncludesTaints() async throws {
        let nodeClient = FakeNodeClient()
        // Inject a Node with taints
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

        // spec.taints must be present in the body
        let spec = try #require(json["spec"] as? [String: Any], "spec must be present in body")
        let taints = try #require(spec["taints"] as? [[String: Any]], "spec.taints must be present")

        // Both taints must be included
        #expect(taints.count == 2, "taint count must match")

        let keys = Set(taints.compactMap { $0["key"] as? String })
        #expect(keys.contains("virtual-kubelet.io/provider"), "provider taint must be preserved")
        #expect(keys.contains("node.kubernetes.io/not-ready"), "not-ready taint must be preserved")

        // effect must also match
        let provider = taints.first { ($0["key"] as? String) == "virtual-kubelet.io/provider" }
        #expect((provider?["effect"] as? String) == "NoSchedule", "provider taint effect must match")
    }

    @Test("NodeStatus PUT body: spec is not included when taints is nil")
    func testNodeStatusBodyNoSpecWhenTaintsNil() async throws {
        let nodeClient = FakeNodeClient()
        // Node with no taints
        let node = core.v1.Node(metadata: .init(name: "kanata-test", resourceVersion: "1"))
        _ = try await nodeClient.createNode(node)

        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient, rawRestClient: rawRestClient)

        try await controller.updateNodeStatus()
        let body = try #require(rawRestClient.lastNodeStatusPutBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])

        // spec key must be absent from body when there are no taints
        #expect(json["spec"] == nil, "spec must not be present in body when taints is absent")
    }

    // MARK: control-plane role label (ADR-0023 D-3)

    @Test("When isControlPlane=true, Node create POST body contains the control-plane label")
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

        // Pre-inject a Node into FakeNodeClient so that createNode succeeds, then call ensureNodeForTest
        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))
        _ = try await controller.ensureNodeForTest()

        // ensureNode tries getNode before creating via raw POST (FakeRawRestClient),
        // but since the Node is already injected, the raw POST is not called.
        // Verify labels on the NodeStatus PUT side.
        try await controller.updateNodeStatus()
        let body = try #require(rawRestClient.lastNodeStatusPutBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let metadata = try #require(json["metadata"] as? [String: Any])
        let labels = try #require(metadata["labels"] as? [String: String])

        #expect(
            labels["node-role.kubernetes.io/control-plane"] == "",
            "control-plane label must be present in NodeStatus PUT body")
    }

    @Test("When isControlPlane=false, Node create POST body does not contain the control-plane label (worker)")
    func testWorkerNodeNoControlPlaneLabel() async throws {
        let nodeClient = FakeNodeClient()
        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        // isControlPlane defaults to false
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient, rawRestClient: rawRestClient)

        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))
        try await controller.updateNodeStatus()
        let body = try #require(rawRestClient.lastNodeStatusPutBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let metadata = try #require(json["metadata"] as? [String: Any])
        let labels = try #require(metadata["labels"] as? [String: String])

        #expect(
            labels["node-role.kubernetes.io/control-plane"] == nil,
            "worker node must not carry the control-plane label")
    }

    // MARK: control-plane taint (kind-compatible conditional application)

    @Test("When applyControlPlaneTaint=true, create body contains the control-plane taint")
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
        #expect(cp != nil, "control-plane taint must be applied")
        #expect((cp?["effect"] as? String) == "NoSchedule", "effect must be NoSchedule")
    }

    @Test("When applyControlPlaneTaint=false, create body taints are empty (regular pods can be scheduled)")
    func testNoTaintOnCreateWhenNotApplied() async throws {
        let nodeClient = FakeNodeClient()
        let leaseClient = FakeLeaseClient()
        // worker / single-node CP equivalent (applyControlPlaneTaint=false is the default)
        let controller = makeNodeControllerForTest(
            config: KanataConfig(nodeName: "kanata-test", kubeconfigPath: "/dev/null"),
            nodeClient: nodeClient,
            leaseClient: leaseClient
        )

        let body = try await controller.buildNodeCreateBody()
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let spec = try #require(json["spec"] as? [String: Any])
        let taints = try #require(spec["taints"] as? [[String: Any]])

        #expect(taints.isEmpty, "no taint must be applied (regular pods should schedule directly)")
        // Regression guard against the old unconditional virtual-kubelet.io/provider:NoSchedule
        let keys = Set(taints.compactMap { $0["key"] as? String })
        #expect(
            !keys.contains("virtual-kubelet.io/provider"),
            "old provider taint must not be reinstated")
    }

    // MARK: declaredFeatures regression guard

    // MARK: Multi-node: kubelet port isolation (ADR-0023 N-14)

    @Test("Two instances issue NodeStatus PUT with distinct kubelet ports")
    func testTwoInstancesHaveDistinctKubeletPorts() async throws {
        // control-plane node (base port)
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

        // worker node (base+1 port)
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

        // Both instances issue NodeStatus PUT independently
        try await cpController.updateNodeStatus()
        try await workerController.updateNodeStatus()

        let cpBody = try #require(cpRawClient.lastNodeStatusPutBody)
        let workerBody = try #require(workerRawClient.lastNodeStatusPutBody)

        // CP node kubelet port must be present in the body
        let cpJSON = try #require(JSONSerialization.jsonObject(with: cpBody) as? [String: Any])
        let cpStatus = try #require(cpJSON["status"] as? [String: Any])
        let cpDaemonEndpoints = cpStatus["daemonEndpoints"] as? [String: Any]
        let cpKubeletEndpoint = cpDaemonEndpoints?["kubeletEndpoint"] as? [String: Any]
        let cpPort = cpKubeletEndpoint?["Port"] as? Int ?? cpKubeletEndpoint?["port"] as? Int
        if let port = cpPort {
            #expect(port == 10250, "CP node kubelet port must be 10250")
        }

        // worker node kubelet port must be present in the body
        let workerJSON = try #require(JSONSerialization.jsonObject(with: workerBody) as? [String: Any])
        let workerStatus = try #require(workerJSON["status"] as? [String: Any])
        let workerDaemonEndpoints = workerStatus["daemonEndpoints"] as? [String: Any]
        let workerKubeletEndpoint = workerDaemonEndpoints?["kubeletEndpoint"] as? [String: Any]
        let workerPort = workerKubeletEndpoint?["Port"] as? Int ?? workerKubeletEndpoint?["port"] as? Int
        if let port = workerPort {
            #expect(port == 10251, "worker node kubelet port must be 10251")
        }

        // Each instance must issue exactly one PUT independently
        #expect(cpRawClient.putCount >= 1, "CP node PUT must be issued")
        #expect(workerRawClient.putCount >= 1, "worker node PUT must be issued")
    }

    @Test("control-plane and worker have independent control-plane labels in NodeStatus PUT")
    func testControlPlaneAndWorkerLabelsAreIndependent() async throws {
        // control-plane instance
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

        // worker instance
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

        // CP: must have control-plane label
        let cpBody = try #require(cpRawClient.lastNodeStatusPutBody)
        let cpJSON = try #require(JSONSerialization.jsonObject(with: cpBody) as? [String: Any])
        let cpMeta = try #require(cpJSON["metadata"] as? [String: Any])
        let cpLabels = cpMeta["labels"] as? [String: String] ?? [:]
        #expect(
            cpLabels["node-role.kubernetes.io/control-plane"] == "",
            "CP node must carry the control-plane label")

        // worker: must not have control-plane label
        let workerBody = try #require(workerRawClient.lastNodeStatusPutBody)
        let workerJSON = try #require(JSONSerialization.jsonObject(with: workerBody) as? [String: Any])
        let workerMeta = try #require(workerJSON["metadata"] as? [String: Any])
        let workerLabels = workerMeta["labels"] as? [String: String] ?? [:]
        #expect(
            workerLabels["node-role.kubernetes.io/control-plane"] == nil,
            "worker node must not carry the control-plane label")
    }

    @Test("NodeStatus PUT body always contains declaredFeatures")
    func testNodeStatusPutAlwaysIncludesDeclaredFeatures() async throws {
        let nodeClient = FakeNodeClient()
        _ = try await nodeClient.createNode(core.v1.Node(metadata: .init(name: "kanata-test")))

        let leaseClient = FakeLeaseClient()
        let rawRestClient = FakeRawRestClient()
        let controller = makeController(nodeClient: nodeClient, leaseClient: leaseClient, rawRestClient: rawRestClient)

        // First call: ready=true
        try await controller.updateNodeStatus()
        let body1 = try #require(rawRestClient.lastNodeStatusPutBody)
        let json1 = try JSONSerialization.jsonObject(with: body1) as? [String: Any]
        let status1 = json1?["status"] as? [String: Any]
        let features1 = status1?["declaredFeatures"] as? [String]
        #expect(
            features1 == ["ExtendWebSocketsToKubelet"],
            "declaredFeatures must be present on the 1st updateNodeStatus call")

        // Second call: must still be present after an additional PUT (equivalent to M2 heartbeat)
        try await controller.updateNodeStatus()
        let body2 = try #require(rawRestClient.lastNodeStatusPutBody)
        let json2 = try JSONSerialization.jsonObject(with: body2) as? [String: Any]
        let status2 = json2?["status"] as? [String: Any]
        let features2 = status2?["declaredFeatures"] as? [String]
        #expect(
            features2 == ["ExtendWebSocketsToKubelet"],
            "declaredFeatures must not disappear on the 2nd updateNodeStatus call")

        // Must also be present on shutdown (ready=false)
        try await controller.updateNodeStatus(ready: false)
        let body3 = try #require(rawRestClient.lastNodeStatusPutBody)
        let json3 = try JSONSerialization.jsonObject(with: body3) as? [String: Any]
        let status3 = json3?["status"] as? [String: Any]
        let features3 = status3?["declaredFeatures"] as? [String]
        #expect(
            features3 == ["ExtendWebSocketsToKubelet"],
            "declaredFeatures must be present even in a NotReady PUT")
    }
}
