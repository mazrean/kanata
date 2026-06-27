// ControlPlaneHealthClientTests — ControlPlaneHealthClient unit tests
//
// Coverage:
//   - ControlPlaneHealthClient.probeReadyz() / probeLivez()
//     * 200 → .ok
//     * non-200 → .notReady(statusCode:)
//     * exception thrown → .unreachable(reason:)
//   - ControlPlaneHealthClient.listPods(namespace:) decoding
//     * Running+Ready Pod → isReady == true
//     * Pending Pod → isReady == false
//     * missing component (empty items) → returns []
//     * non-2xx → ControlPlaneHealthError.podListFailed
//     * body is nil → returns []
//
// Test framework: Swift Testing (import Testing, @Suite/@Test/#expect)
// Style: follows Tests/KanataCoreTests/RawRestClientTests.swift

import Foundation
import Logging
import Testing

@testable import KanataCore

// MARK: - ScriptedRawRestClient

/// RawRestClient that returns preset responses in sequence for consecutive calls.
/// When responses are exhausted the last response is repeated.
final class ScriptedRawRestClient: RawRestClient, @unchecked Sendable {
    /// Result for each call (a response or an error).
    enum Outcome: Sendable {
        case response(RawRestResponse)
        case failure(any Error)
    }

    private let lock = NSLock()
    private var outcomes: [Outcome]

    init(outcomes: [Outcome]) {
        self.outcomes = outcomes
    }

    /// Convenience initializer: always returns a fixed response.
    convenience init(fixed: RawRestResponse) {
        self.init(outcomes: [.response(fixed)])
    }

    /// Convenience initializer: always throws an error.
    convenience init(error: any Error) {
        self.init(outcomes: [.failure(error)])
    }

    private func next() -> Outcome {
        lock.lock()
        defer { lock.unlock() }
        if outcomes.isEmpty { return .response(RawRestResponse(statusCode: 200, body: nil)) }
        if outcomes.count == 1 { return outcomes[0] }
        return outcomes.removeFirst()
    }

    func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
        switch next() {
        case .response(let response): return response
        case .failure(let error): throw error
        }
    }

    func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        switch next() {
        case .response(let response): return response
        case .failure(let error): throw error
        }
    }

    func post(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        switch next() {
        case .response(let response): return response
        case .failure(let error): throw error
        }
    }

    func patch(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        switch next() {
        case .response(let response): return response
        case .failure(let error): throw error
        }
    }
}

// MARK: - HealthProbeResult Tests

@Suite("ControlPlaneHealthClient.probe")
struct ControlPlaneHealthClientProbeTests {
    private let logger = Logger(label: "test.health.probe")

    // MARK: probeReadyz

    @Test("probeReadyz: 200 → .ok")
    func probeReadyzOk() async {
        let client = ScriptedRawRestClient(fixed: RawRestResponse(statusCode: 200, body: nil))
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let result = await healthClient.probeReadyz()

        #expect(result == .ok, "200 should be .ok")
        #expect(result.isReady, "isReady should be true")
    }

    @Test("probeReadyz: 503 → .notReady(statusCode: 503)")
    func probeReadyzNotReady() async {
        let client = ScriptedRawRestClient(fixed: RawRestResponse(statusCode: 503, body: nil))
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let result = await healthClient.probeReadyz()

        if case .notReady(let code) = result {
            #expect(code == 503, "statusCode should be 503")
        } else {
            Issue.record("expected .notReady(503); actual: \(result)")
        }
        #expect(!result.isReady, "isReady should be false")
    }

    @Test("probeReadyz: exception thrown → .unreachable")
    func probeReadyzUnreachable() async {
        struct ConnRefused: Error {}
        let client = ScriptedRawRestClient(error: ConnRefused())
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let result = await healthClient.probeReadyz()

        if case .unreachable = result {
            // expected
        } else {
            Issue.record("expected .unreachable; actual: \(result)")
        }
        #expect(!result.isReady)
    }

    // MARK: probeLivez

    @Test("probeLivez: 200 → .ok")
    func probeLivezOk() async {
        let client = ScriptedRawRestClient(fixed: RawRestResponse(statusCode: 200, body: nil))
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let result = await healthClient.probeLivez()

        #expect(result == .ok)
    }

    @Test("probeLivez: 500 → .notReady(statusCode: 500)")
    func probeLivezNotReady() async {
        let client = ScriptedRawRestClient(fixed: RawRestResponse(statusCode: 500, body: nil))
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let result = await healthClient.probeLivez()

        if case .notReady(let code) = result {
            #expect(code == 500)
        } else {
            Issue.record("expected .notReady(500); actual: \(result)")
        }
    }

    @Test("probeLivez: TLS-equivalent exception → .unreachable")
    func probeLivezTLSError() async {
        struct TLSError: Error {}
        let client = ScriptedRawRestClient(error: TLSError())
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let result = await healthClient.probeLivez()

        if case .unreachable(let reason) = result {
            // reason should contain some string
            #expect(!reason.isEmpty, "unreachable.reason should not be empty")
        } else {
            Issue.record("expected .unreachable; actual: \(result)")
        }
    }
}

// MARK: - listPods Tests

@Suite("ControlPlaneHealthClient.listPods")
struct ControlPlaneHealthClientListPodsTests {
    private let logger = Logger(label: "test.health.pods")

    // MARK: Fixtures

    /// kube-system pods response containing 2 Running+Ready CP component pods.
    private static let runningReadyPodsJSON = Data(
        """
        {
            "apiVersion": "v1",
            "kind": "PodList",
            "items": [
                {
                    "metadata": {
                        "name": "kube-apiserver-kanata-test",
                        "namespace": "kube-system",
                        "annotations": {
                            "kubernetes.io/config.mirror": "abc123"
                        }
                    },
                    "status": {
                        "phase": "Running",
                        "conditions": [
                            {"type": "Ready", "status": "True"},
                            {"type": "Initialized", "status": "True"}
                        ],
                        "containerStatuses": [
                            {"ready": true}
                        ]
                    }
                },
                {
                    "metadata": {
                        "name": "etcd-kanata-test",
                        "namespace": "kube-system",
                        "annotations": {
                            "kubernetes.io/config.mirror": "def456"
                        }
                    },
                    "status": {
                        "phase": "Running",
                        "conditions": [
                            {"type": "Ready", "status": "True"}
                        ],
                        "containerStatuses": [
                            {"ready": true}
                        ]
                    }
                }
            ]
        }
        """.utf8)

    /// Response containing a Pending Pod (unscheduled / container not started).
    private static let pendingPodJSON = Data(
        """
        {
            "apiVersion": "v1",
            "kind": "PodList",
            "items": [
                {
                    "metadata": {
                        "name": "kube-scheduler-kanata-test",
                        "namespace": "kube-system"
                    },
                    "status": {
                        "phase": "Pending"
                    }
                }
            ]
        }
        """.utf8)

    /// Response with no pods (empty items array).
    private static let emptyPodsJSON = Data(
        """
        {
            "apiVersion": "v1",
            "kind": "PodList",
            "items": []
        }
        """.utf8)

    /// Response where a pod has multiple containers but some are not Ready.
    private static let partiallyReadyJSON = Data(
        """
        {
            "apiVersion": "v1",
            "kind": "PodList",
            "items": [
                {
                    "metadata": {
                        "name": "coredns-kanata-test",
                        "namespace": "kube-system"
                    },
                    "status": {
                        "phase": "Running",
                        "conditions": [
                            {"type": "Ready", "status": "True"}
                        ],
                        "containerStatuses": [
                            {"ready": true},
                            {"ready": false}
                        ]
                    }
                }
            ]
        }
        """.utf8)

    // MARK: Tests

    @Test("Running+Ready Pod → isReady == true")
    func runningReadyPodsAreReady() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: Self.runningReadyPodsJSON)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let pods = try await healthClient.listPods(namespace: "kube-system")

        #expect(pods.count == 2, "should return 2 pods")
        for pod in pods {
            #expect(pod.isReady, "\(pod.name) should be Ready")
            #expect(pod.phase == "Running")
            #expect(pod.readyConditionStatus == "True")
            #expect(pod.allContainersReady)
        }
    }

    @Test("Pending Pod → isReady == false")
    func pendingPodIsNotReady() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: Self.pendingPodJSON)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let pods = try await healthClient.listPods(namespace: "kube-system")

        #expect(pods.count == 1)
        let pod = try #require(pods.first)
        #expect(pod.name == "kube-scheduler-kanata-test")
        #expect(pod.phase == "Pending")
        #expect(!pod.isReady, "Pending Pod should not be Ready")
    }

    @Test("empty items → returns empty array")
    func emptyItemsReturnsEmpty() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: Self.emptyPodsJSON)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let pods = try await healthClient.listPods(namespace: "kube-system")

        #expect(pods.isEmpty, "should return an empty array for empty items")
    }

    @Test("body is nil → returns empty array")
    func nilBodyReturnsEmpty() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: nil)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let pods = try await healthClient.listPods(namespace: "kube-system")

        #expect(pods.isEmpty, "should return an empty array for nil body")
    }

    @Test("some containers not Ready → isReady == false")
    func partialContainerReadiness() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: Self.partiallyReadyJSON)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let pods = try await healthClient.listPods(namespace: "kube-system")

        #expect(pods.count == 1)
        let pod = try #require(pods.first)
        #expect(!pod.allContainersReady, "a pod with some containers not Ready should have allContainersReady == false")
        #expect(!pod.isReady)
    }

    @Test("503 response → throws ControlPlaneHealthError.podListFailed")
    func nonOKStatusThrows() async {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 503, body: Data("Service Unavailable".utf8))
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        await #expect(throws: ControlPlaneHealthError.self) {
            _ = try await healthClient.listPods(namespace: "kube-system")
        }
    }

    @Test("404 response → throws ControlPlaneHealthError.podListFailed(statusCode: 404)")
    func notFoundStatusThrows() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 404, body: nil)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        do {
            _ = try await healthClient.listPods(namespace: "kube-system")
            Issue.record("an error should have been thrown")
        } catch let err as ControlPlaneHealthError {
            if case .podListFailed(let code, _) = err {
                #expect(code == 404)
            } else {
                Issue.record("unexpected ControlPlaneHealthError: \(err)")
            }
        } catch {
            Issue.record("unexpected error type: \(error)")
        }
    }

    @Test("pod with mirror annotation → annotation is reflected in annotations")
    func podAnnotationsPreserved() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: Self.runningReadyPodsJSON)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let pods = try await healthClient.listPods(namespace: "kube-system")

        let apiserver = try #require(pods.first { $0.name.hasPrefix("kube-apiserver") })
        #expect(
            apiserver.annotations["kubernetes.io/config.mirror"] != nil,
            "mirror annotation should be preserved")
    }

    @Test("pod without annotations → annotations is an empty dictionary")
    func podWithoutAnnotationsHasEmptyDict() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: Self.pendingPodJSON)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let pods = try await healthClient.listPods(namespace: "kube-system")

        let pod = try #require(pods.first)
        #expect(pod.annotations.isEmpty, "a pod without annotations should have an empty dictionary")
    }
}

// MARK: - getPod Tests

@Suite("ControlPlaneHealthClient.getPod")
struct ControlPlaneHealthClientGetPodTests {
    private let logger = Logger(label: "test.health.getpod")

    /// JSON for a single Running+Ready pod.
    private static let readyPodJSON = Data(
        """
        {
            "metadata": {"name": "etcd-kanata-test", "namespace": "kube-system"},
            "status": {
                "phase": "Running",
                "conditions": [{"type": "Ready", "status": "True"}],
                "containerStatuses": [{"ready": true}]
            }
        }
        """.utf8)

    /// JSON for a single Pending pod.
    private static let pendingPodJSON = Data(
        """
        {
            "metadata": {"name": "kube-scheduler-kanata-test", "namespace": "kube-system"},
            "status": {
                "phase": "Pending"
            }
        }
        """.utf8)

    @Test("2xx + Ready single pod → returns PodReadinessInfo(isReady=true)")
    func twoXXReadyPodReturnsInfo() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: Self.readyPodJSON)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let info = try await healthClient.getPod(name: "etcd-kanata-test", namespace: "kube-system")

        let pod = try #require(info, "2xx+Ready pod should not be nil")
        #expect(pod.name == "etcd-kanata-test")
        #expect(pod.isReady, "Running+Ready pod should have isReady=true")
    }

    @Test("2xx + Pending single pod → returns PodReadinessInfo(isReady=false)")
    func twoXXPendingPodReturnsInfo() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: Self.pendingPodJSON)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let info = try await healthClient.getPod(name: "kube-scheduler-kanata-test", namespace: "kube-system")

        let pod = try #require(info, "2xx+Pending pod should not be nil")
        #expect(pod.phase == "Pending")
        #expect(!pod.isReady, "Pending pod should have isReady=false")
    }

    @Test("404 → returns nil (does not throw)")
    func notFoundReturnsNil() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 404, body: nil)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let info = try await healthClient.getPod(name: "no-such-pod", namespace: "kube-system")

        #expect(info == nil, "404 should return nil (not throw)")
    }

    @Test("503 → throws ControlPlaneHealthError.getPodFailed")
    func serverErrorThrows() async {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 503, body: Data("Service Unavailable".utf8))
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        await #expect(throws: ControlPlaneHealthError.self) {
            _ = try await healthClient.getPod(name: "etcd-kanata-test", namespace: "kube-system")
        }
    }

    @Test("503 → getPodFailed statusCode is 503")
    func serverErrorHasCorrectStatusCode() async {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 503, body: nil)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        do {
            _ = try await healthClient.getPod(name: "etcd-kanata-test", namespace: "kube-system")
            Issue.record("an error should have been thrown")
        } catch let err as ControlPlaneHealthError {
            if case .getPodFailed(let code, _) = err {
                #expect(code == 503, "getPodFailed statusCode should be 503")
            } else {
                Issue.record("unexpected ControlPlaneHealthError: \(err)")
            }
        } catch {
            Issue.record("unexpected error type: \(error)")
        }
    }

    @Test("2xx but body is nil → returns nil")
    func twoXXNilBodyReturnsNil() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: nil)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let info = try await healthClient.getPod(name: "etcd-kanata-test", namespace: "kube-system")

        #expect(info == nil, "2xx without body should return nil")
    }

    @Test("transport error → throw propagates to caller")
    func transportErrorPropagates() async {
        struct NetworkError: Error {}
        let client = ScriptedRawRestClient(error: NetworkError())
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        var threw = false
        do {
            _ = try await healthClient.getPod(name: "etcd-kanata-test", namespace: "kube-system")
        } catch {
            threw = true
        }
        #expect(threw, "transport error should propagate as a throw")
    }
}

// MARK: - PodReadinessInfo Unit Tests

@Suite("PodReadinessInfo")
struct PodReadinessInfoTests {

    @Test("Running + readyCondition True + allContainersReady → isReady true")
    func isReadyWhenAllConditionsOk() {
        let pod = PodReadinessInfo(
            name: "etcd-node",
            phase: "Running",
            readyConditionStatus: "True",
            allContainersReady: true
        )
        #expect(pod.isReady)
    }

    @Test("phase is Pending → isReady false")
    func notReadyWhenPending() {
        let pod = PodReadinessInfo(
            name: "kube-scheduler-node",
            phase: "Pending",
            readyConditionStatus: nil,
            allContainersReady: false
        )
        #expect(!pod.isReady)
    }

    @Test("readyConditionStatus is False → isReady false")
    func notReadyWhenConditionFalse() {
        let pod = PodReadinessInfo(
            name: "coredns-node",
            phase: "Running",
            readyConditionStatus: "False",
            allContainersReady: true
        )
        #expect(!pod.isReady)
    }

    @Test("allContainersReady is false → isReady false")
    func notReadyWhenContainersNotReady() {
        let pod = PodReadinessInfo(
            name: "kube-apiserver-node",
            phase: "Running",
            readyConditionStatus: "True",
            allContainersReady: false
        )
        #expect(!pod.isReady)
    }
}

// MARK: - HealthProbeResult Unit Tests

@Suite("HealthProbeResult")
struct HealthProbeResultTests {

    @Test("isReady: .ok → true")
    func isReadyOk() {
        #expect(HealthProbeResult.ok.isReady)
    }

    @Test("isReady: .notReady → false")
    func isReadyNotReady() {
        #expect(!HealthProbeResult.notReady(statusCode: 503).isReady)
    }

    @Test("isReady: .unreachable → false")
    func isReadyUnreachable() {
        #expect(!HealthProbeResult.unreachable(reason: "conn refused").isReady)
    }

    @Test("Equatable: .ok == .ok")
    func equatableOk() {
        #expect(HealthProbeResult.ok == .ok)
    }

    @Test("Equatable: .notReady(503) == .notReady(503)")
    func equatableNotReady() {
        #expect(HealthProbeResult.notReady(statusCode: 503) == .notReady(statusCode: 503))
    }

    @Test("Equatable: .notReady(503) != .notReady(500)")
    func equatableNotReadyDifferentCode() {
        #expect(HealthProbeResult.notReady(statusCode: 503) != .notReady(statusCode: 500))
    }
}
