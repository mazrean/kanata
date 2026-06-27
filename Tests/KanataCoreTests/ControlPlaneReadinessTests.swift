// ControlPlaneReadinessTests — ControlPlaneReadiness unit tests
//
// Coverage:
//   - Phase A (apiserver /readyz) polling
//     * phase transitions: unreachable → reachable-not-ready → ready
//     * timeout → success=false, all components notReady
//   - Phase B (mirror pod Ready wait)
//     * scenario where components become Ready one by one
//     * success=true when all 5 components are Ready
//     * timeout → success=false, list of not-yet-Ready components
//   - onProgress callback is called in the expected order
//
// Test framework: Swift Testing (import Testing, @Suite/@Test/#expect)
// Style: follows Tests/PodControllerTests/ProbeRunnerTests.swift
//
// Note: because the implementation depends on Task.sleep, timeouts are set short (< 2s)
//       so the entire test suite completes within 30s.

import Foundation
import Logging
import Testing

@testable import KanataCore

// MARK: - ScriptedHealthClient

/// Client that returns a preset response sequence for each get(path:) call.
///
/// When responses are exhausted the last element is repeated.
/// Thread-safe: protected with NSLock.
final class ScriptedHealthClient: RawRestClient, @unchecked Sendable {
    enum Response: Sendable {
        /// A successful HTTP response.
        case http(statusCode: Int, body: Data?)
        /// Throws an exception (simulates connection refused / TLS errors, etc.).
        case error(String)
    }

    private let lock = NSLock()
    private var responses: [Response]

    init(_ responses: [Response]) {
        self.responses = responses
    }

    private func next() -> Response {
        lock.lock()
        defer { lock.unlock() }
        guard !responses.isEmpty else {
            return .http(statusCode: 200, body: nil)
        }
        if responses.count == 1 { return responses[0] }
        return responses.removeFirst()
    }

    func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
        switch next() {
        case .http(let code, let body):
            return RawRestResponse(statusCode: code, body: body)
        case .error(let msg):
            struct ScriptedError: Error, CustomStringConvertible {
                let description: String
            }
            throw ScriptedError(description: msg)
        }
    }

    func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }

    func post(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 201, body: nil)
    }

    func patch(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }
}

// MARK: - PathRoutedHealthClient

/// Client that routes responses based on path.
///
/// /readyz and /livez use sequential responses like ScriptedHealthClient.
/// /api/v1/namespaces/kube-system/pods/<name> is resolved via the podResponders table.
/// Paths not registered in podResponders return 404.
/// Thread-safe: protected with NSLock.
final class PathRoutedHealthClient: RawRestClient, @unchecked Sendable {
    enum Response: Sendable {
        case http(statusCode: Int, body: Data?)
        case error(String)
    }

    /// Sequential responses for /readyz and /livez.
    private let lock = NSLock()
    private var healthResponses: [Response]

    /// pod name → sequential responses. Consumes from the front on each call and repeats the last.
    private var podResponders: [String: [Response]]

    /// Sequential responses for listPods (/api/v1/namespaces/kube-system/pods).
    /// When nil, always throws an error (simulates large LIST failure).
    private var listPodsResponses: [Response]?

    /// Sequential responses for /serviceaccounts/ GET (Phase C).
    /// Default is always 200 (default SA already exists) to pass existing happy-path tests.
    private var serviceAccountResponses: [Response]

    init(
        healthResponses: [Response],
        podResponders: [String: [Response]],
        listPodsResponses: [Response]? = nil,
        serviceAccountResponses: [Response] = [.http(statusCode: 200, body: nil)]
    ) {
        self.healthResponses = healthResponses
        self.podResponders = podResponders
        self.listPodsResponses = listPodsResponses
        self.serviceAccountResponses = serviceAccountResponses
    }

    private func nextHealth() -> Response {
        lock.lock()
        defer { lock.unlock() }
        guard !healthResponses.isEmpty else { return .http(statusCode: 200, body: nil) }
        if healthResponses.count == 1 { return healthResponses[0] }
        return healthResponses.removeFirst()
    }

    private func nextPod(name: String) -> Response {
        lock.lock()
        defer { lock.unlock() }
        guard var seq = podResponders[name], !seq.isEmpty else {
            return .http(statusCode: 404, body: nil)
        }
        let response: Response
        if seq.count == 1 {
            response = seq[0]
        } else {
            response = seq.removeFirst()
            podResponders[name] = seq
        }
        return response
    }

    private func nextListPods() -> Response {
        lock.lock()
        defer { lock.unlock() }
        guard var seq = listPodsResponses, !seq.isEmpty else {
            struct ListPodsDisabled: Error, CustomStringConvertible {
                let description = "listPods disabled (simulating large-response stall)"
            }
            return .error("listPods disabled (simulating large-response stall)")
        }
        let response: Response
        if seq.count == 1 {
            response = seq[0]
        } else {
            response = seq.removeFirst()
            listPodsResponses = seq
        }
        return response
    }

    private func nextServiceAccount() -> Response {
        lock.lock()
        defer { lock.unlock() }
        guard !serviceAccountResponses.isEmpty else { return .http(statusCode: 200, body: nil) }
        if serviceAccountResponses.count == 1 { return serviceAccountResponses[0] }
        return serviceAccountResponses.removeFirst()
    }

    func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
        let response: Response
        if path == "/readyz" || path == "/livez" {
            response = nextHealth()
        } else if path.hasPrefix("/api/v1/namespaces/kube-system/pods/") {
            let name = String(path.dropFirst("/api/v1/namespaces/kube-system/pods/".count))
            response = nextPod(name: name)
        } else if path == "/api/v1/namespaces/kube-system/pods" {
            response = nextListPods()
        } else if path.contains("/serviceaccounts/") {
            response = nextServiceAccount()
        } else {
            response = .http(statusCode: 404, body: nil)
        }

        switch response {
        case .http(let code, let body):
            return RawRestResponse(statusCode: code, body: body)
        case .error(let msg):
            struct RoutedError: Error, CustomStringConvertible {
                let description: String
            }
            throw RoutedError(description: msg)
        }
    }

    func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }

    func post(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 201, body: nil)
    }

    func patch(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }
}

// MARK: - Fixtures (single pod JSON)

private enum PodFixtures {

    /// JSON for a single pod that is Running+Ready.
    static func readyPodJSON(name: String) -> Data {
        Data(
            """
            {
                "metadata": {"name": "\(name)", "namespace": "kube-system"},
                "status": {
                    "phase": "Running",
                    "conditions": [{"type": "Ready", "status": "True"}],
                    "containerStatuses": [{"ready": true}]
                }
            }
            """.utf8)
    }

    /// JSON for a single pod that is Pending.
    static func pendingPodJSON(name: String) -> Data {
        Data(
            """
            {
                "metadata": {"name": "\(name)", "namespace": "kube-system"},
                "status": {
                    "phase": "Pending"
                }
            }
            """.utf8)
    }

    /// Generates a podResponders table where per-pod GET returns Ready for all components.
    static func allReadyResponders(nodeName: String) -> [String: [PathRoutedHealthClient.Response]] {
        var table: [String: [PathRoutedHealthClient.Response]] = [:]
        for component in ControlPlaneComponent.allCases {
            let name = "\(component.staticPodName)-\(nodeName)"
            table[name] = [.http(statusCode: 200, body: readyPodJSON(name: name))]
        }
        return table
    }

    /// podResponders table where only the specified components are Ready; the rest are Pending.
    static func onlyReadyResponders(
        ready: Set<ControlPlaneComponent>,
        nodeName: String
    ) -> [String: [PathRoutedHealthClient.Response]] {
        var table: [String: [PathRoutedHealthClient.Response]] = [:]
        for component in ControlPlaneComponent.allCases {
            let name = "\(component.staticPodName)-\(nodeName)"
            if ready.contains(component) {
                table[name] = [.http(statusCode: 200, body: readyPodJSON(name: name))]
            } else {
                table[name] = [.http(statusCode: 200, body: pendingPodJSON(name: name))]
            }
        }
        return table
    }
}

// MARK: - ControlPlaneReadiness Tests

@Suite("ControlPlaneReadiness")
struct ControlPlaneReadinessTests {

    private let logger = Logger(label: "test.cp-readiness")
    private let nodeName = "kanata-test"

    // MARK: - Phase A: apiserver wait

    @Test("Phase A: phase transitions unreachable → notReady → ready")
    func phaseATransitions() async {
        // Phase A: succeeds on the 3rd attempt. Phase B: all components immediately Ready.
        let client = PathRoutedHealthClient(
            healthResponses: [
                .error("connection refused"),  // /readyz attempt 1
                .http(statusCode: 503, body: nil),  // /readyz attempt 2
                .http(statusCode: 200, body: nil),  // /readyz attempt 3 → Phase A complete
            ],
            podResponders: PodFixtures.allReadyResponders(nodeName: nodeName)
        )

        nonisolated(unsafe) var progressEvents: [ReadinessProgress] = []
        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .seconds(60),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        let result = await waiter.wait { event in
            progressEvents.append(event)
        }

        #expect(result.success, "all components became Ready so success should be true")

        // apiserverWaiting called at least 3 times
        let waitingEvents = progressEvents.compactMap {
            if case .apiserverWaiting(let attempt) = $0 { return attempt } else { return nil }
        }
        #expect(waitingEvents.count >= 3, "apiserverWaiting should be called 3 or more times")

        // apiserverReady was called
        let hasApiserverReady = progressEvents.contains {
            if case .apiserverReady = $0 { return true } else { return false }
        }
        #expect(hasApiserverReady, "apiserverReady event should fire")
    }

    @Test("Phase A timeout: apiserver never responds → success=false")
    func phaseATimeout() async {
        // always connection refused
        let client = ScriptedHealthClient([.error("connection refused")])
        nonisolated(unsafe) var progressEvents: [ReadinessProgress] = []

        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .milliseconds(100),  // timeout immediately after 100ms
            pollInterval: .milliseconds(10),
            logger: logger
        )

        let result = await waiter.wait { event in
            progressEvents.append(event)
        }

        #expect(!result.success, "success should be false on timeout")
        #expect(
            result.notReady.count == ControlPlaneComponent.allCases.count,
            "all components should be notReady on timeout")

        // apiserverReady is not called
        let hasApiserverReady = progressEvents.contains {
            if case .apiserverReady = $0 { return true } else { return false }
        }
        #expect(!hasApiserverReady, "apiserverReady should not be called on timeout")
    }

    // MARK: - Phase B: component Ready wait

    @Test("Phase B: components become Ready one by one")
    func phaseBComponentsAppearOneByOne() async {
        // Phase A: succeeds immediately
        // Phase B:
        //   attempt 1: only etcd is Ready; the rest are Pending
        //   attempt 2: etcd is already latched and skipped; apiserver becomes Ready; rest remain Pending
        //   attempt 3+: all components become Ready
        //
        // Set up the response sequence for each pod.
        let nodeName = nodeName
        var podResponders: [String: [PathRoutedHealthClient.Response]] = [:]

        // etcd: Ready from attempt 1
        let etcdName = "etcd-\(nodeName)"
        podResponders[etcdName] = [.http(statusCode: 200, body: PodFixtures.readyPodJSON(name: etcdName))]

        // kube-apiserver: Pending on attempt 1 → Ready from attempt 2
        let apiName = "kube-apiserver-\(nodeName)"
        podResponders[apiName] = [
            .http(statusCode: 200, body: PodFixtures.pendingPodJSON(name: apiName)),
            .http(statusCode: 200, body: PodFixtures.readyPodJSON(name: apiName)),
        ]

        // remaining components: Pending on attempts 1 and 2 → Ready from attempt 3
        for component in [ControlPlaneComponent.kubeControllerManager, .kubeScheduler, .coredns] {
            let name = "\(component.staticPodName)-\(nodeName)"
            podResponders[name] = [
                .http(statusCode: 200, body: PodFixtures.pendingPodJSON(name: name)),
                .http(statusCode: 200, body: PodFixtures.pendingPodJSON(name: name)),
                .http(statusCode: 200, body: PodFixtures.readyPodJSON(name: name)),
            ]
        }

        let client = PathRoutedHealthClient(
            healthResponses: [.http(statusCode: 200, body: nil)],
            podResponders: podResponders
        )

        nonisolated(unsafe) var componentReadyEvents: [ControlPlaneComponent] = []
        nonisolated(unsafe) var progressEvents: [ReadinessProgress] = []

        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .seconds(60),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        let result = await waiter.wait { event in
            progressEvents.append(event)
            if case .componentReady(let component) = event {
                componentReadyEvents.append(component)
            }
        }

        #expect(result.success, "all components became Ready so success should be true")
        #expect(
            componentReadyEvents.count == ControlPlaneComponent.allCases.count,
            "componentReady should be called 5 times")

        // etcd should be the first to become Ready
        #expect(componentReadyEvents.first == .etcd, "etcd should become Ready first")

        // componentReady for each component fires exactly once
        for component in ControlPlaneComponent.allCases {
            let count = componentReadyEvents.filter { $0 == component }.count
            #expect(count == 1, "componentReady for \(component) should be called exactly once")
        }
    }

    @Test("Phase B timeout: some components never become Ready → structured result")
    func phaseBTimeout() async {
        // Phase A: succeeds immediately; Phase B: only etcd stays Ready forever; others remain Pending.
        let nodeName = nodeName
        var podResponders: [String: [PathRoutedHealthClient.Response]] = [:]

        let etcdName = "etcd-\(nodeName)"
        podResponders[etcdName] = [.http(statusCode: 200, body: PodFixtures.readyPodJSON(name: etcdName))]

        for component in [ControlPlaneComponent.kubeApiserver, .kubeControllerManager, .kubeScheduler, .coredns] {
            let name = "\(component.staticPodName)-\(nodeName)"
            podResponders[name] = [.http(statusCode: 200, body: PodFixtures.pendingPodJSON(name: name))]
        }

        let client = PathRoutedHealthClient(
            healthResponses: [.http(statusCode: 200, body: nil)],
            podResponders: podResponders
        )

        nonisolated(unsafe) var componentReadyEvents: [ControlPlaneComponent] = []

        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .milliseconds(200),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        let result = await waiter.wait { event in
            if case .componentReady(let component) = event {
                componentReadyEvents.append(component)
            }
        }

        #expect(!result.success, "success should be false on timeout")

        // notReady contains all components except etcd
        let notReadyComponents = Set(result.notReady)
        #expect(!notReadyComponents.contains(.etcd), "etcd is Ready so it should not be in notReady")
        #expect(notReadyComponents.contains(.kubeApiserver))
        #expect(notReadyComponents.contains(.kubeControllerManager))
        #expect(notReadyComponents.contains(.kubeScheduler))
        #expect(notReadyComponents.contains(.coredns))

        // components count equals the total number of components
        #expect(result.components.count == ControlPlaneComponent.allCases.count)
    }

    @Test("Phase B: all components are Ready from the start → immediate success=true")
    func phaseBAllReadyImmediately() async {
        let client = PathRoutedHealthClient(
            healthResponses: [.http(statusCode: 200, body: nil)],
            podResponders: PodFixtures.allReadyResponders(nodeName: nodeName)
        )

        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .seconds(60),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        let result = await waiter.wait { _ in }

        #expect(result.success)
        #expect(result.notReady.isEmpty, "notReady should be empty since all components are Ready")
    }

    // MARK: - progress callback ordering

    @Test("progress callbacks are called in the order: apiserverWaiting → apiserverReady → componentReady")
    func progressCallbackOrder() async {
        let client = PathRoutedHealthClient(
            healthResponses: [
                .error("not yet"),  // /readyz attempt 1 → unreachable
                .http(statusCode: 200, body: nil),  // /readyz attempt 2 → Phase A complete
            ],
            podResponders: PodFixtures.allReadyResponders(nodeName: nodeName)
        )

        nonisolated(unsafe) var events: [ReadinessProgress] = []

        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .seconds(60),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        _ = await waiter.wait { event in
            events.append(event)
        }

        // first event is apiserverWaiting
        if let first = events.first {
            if case .apiserverWaiting = first {
                // ok
            } else {
                Issue.record("the first event should be apiserverWaiting; actual: \(first)")
            }
        } else {
            Issue.record("no progress events were fired at all")
        }

        // apiserverReady comes after apiserverWaiting
        let apiserverReadyIdx = events.firstIndex {
            if case .apiserverReady = $0 { return true } else { return false }
        }
        let lastWaitingIdx = events.indices.filter {
            if case .apiserverWaiting = events[$0] { return true } else { return false }
        }.last

        if let waitingIdx = lastWaitingIdx, let readyIdx = apiserverReadyIdx {
            #expect(
                waitingIdx < readyIdx,
                "apiserverWaiting should come before apiserverReady")
        }

        // componentReady comes after apiserverReady
        let firstComponentReadyIdx = events.firstIndex {
            if case .componentReady = $0 { return true } else { return false }
        }
        if let readyIdx = apiserverReadyIdx, let componentIdx = firstComponentReadyIdx {
            #expect(
                readyIdx < componentIdx,
                "apiserverReady should come before componentReady")
        }
    }

    @Test("progress: apiserverWaiting attempt starts at 1 and increases monotonically")
    func progressAttemptMonotonicallyIncreasing() async {
        // 3 failures then success
        let client = PathRoutedHealthClient(
            healthResponses: [
                .error("refused"),
                .http(statusCode: 503, body: nil),
                .error("refused again"),
                .http(statusCode: 200, body: nil),  // Phase A complete
            ],
            podResponders: PodFixtures.allReadyResponders(nodeName: nodeName)
        )

        nonisolated(unsafe) var attempts: [Int] = []

        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .seconds(60),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        _ = await waiter.wait { event in
            if case .apiserverWaiting(let attempt) = event {
                attempts.append(attempt)
            }
        }

        #expect(attempts.count >= 3, "apiserverWaiting should be called at least 3 times")
        // starts at 1 and is consecutive
        #expect(attempts.first == 1, "attempt should start at 1")
        for index in 1..<attempts.count {
            #expect(
                attempts[index] == attempts[index - 1] + 1,
                "attempt should increase monotonically: \(attempts[index-1]) → \(attempts[index])")
        }
    }

    // MARK: - ReadinessResult auxiliary properties

    @Test("ReadinessResult.notReady: returns not-yet-Ready components")
    func readinessResultNotReadyProp() {
        let statuses = ControlPlaneComponent.allCases.map { component in
            ComponentStatus(
                component: component,
                isReady: component == .etcd,  // only etcd is Ready
                podName: "\(component.rawValue)-node"
            )
        }
        let result = ReadinessResult(success: false, components: statuses, elapsed: .seconds(1))

        #expect(
            result.notReady.count == ControlPlaneComponent.allCases.count - 1,
            "all components except etcd should be in notReady")
        #expect(!result.notReady.contains(.etcd), "etcd should not be in notReady")
        #expect(result.notReady.contains(.kubeApiserver))
        #expect(result.notReady.contains(.kubeControllerManager))
        #expect(result.notReady.contains(.kubeScheduler))
        #expect(result.notReady.contains(.coredns))
    }

    @Test("ReadinessResult: notReady is empty when success=true")
    func readinessResultSuccessNotReadyEmpty() {
        let statuses = ControlPlaneComponent.allCases.map { component in
            ComponentStatus(component: component, isReady: true, podName: "\(component.rawValue)-node")
        }
        let result = ReadinessResult(success: true, components: statuses, elapsed: .seconds(5))

        #expect(result.success)
        #expect(result.notReady.isEmpty)
    }

    // MARK: - Phase B: transient per-pod GET errors are treated as continuations

    @Test("Phase B: continues waiting even when per-pod GET temporarily fails")
    func phaseBGetPodTransientError() async {
        // Phase A: succeeds immediately
        // each pod: error on attempt 1 → Ready from attempt 2
        let nodeName = nodeName
        var podResponders: [String: [PathRoutedHealthClient.Response]] = [:]
        for component in ControlPlaneComponent.allCases {
            let name = "\(component.staticPodName)-\(nodeName)"
            podResponders[name] = [
                .error("transient error"),
                .http(statusCode: 200, body: PodFixtures.readyPodJSON(name: name)),
            ]
        }

        let client = PathRoutedHealthClient(
            healthResponses: [.http(statusCode: 200, body: nil)],
            podResponders: podResponders
        )

        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .seconds(60),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        let result = await waiter.wait { _ in }

        #expect(result.success, "should eventually succeed even with transient getPod errors")
    }

    // MARK: - Regression guard: large listPods always failing, small getPod succeeds

    @Test("all components are confirmed and success=true when small getPod succeeds even though large listPods always fails")
    func largeListFailsButSmallGetSucceeds() async {
        // Core regression-guard test for the fix applied on real hardware.
        // listPodsResponses = nil → all listPods calls throw an error.
        // per-pod GET returns all components Ready.
        // → verify that waitForComponents can return success=true.
        let client = PathRoutedHealthClient(
            healthResponses: [.http(statusCode: 200, body: nil)],  // Phase A: succeeds immediately
            podResponders: PodFixtures.allReadyResponders(nodeName: nodeName),
            listPodsResponses: nil  // listPods always fails
        )

        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .seconds(60),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        let result = await waiter.wait { _ in }

        #expect(
            result.success,
            "should be success=true when small getPod succeeds even though large listPods always fails")
        #expect(result.notReady.isEmpty, "notReady should be empty since all components are Ready")
    }

    // MARK: - Phase C: default ServiceAccount wait

    @Test("Phase C: SA is created after a delay (404→404→200) → success=true")
    func phaseCServiceAccountDelayed() async {
        // Phase A/B succeed immediately. default SA returns 404 twice then 200.
        let client = PathRoutedHealthClient(
            healthResponses: [.http(statusCode: 200, body: nil)],
            podResponders: PodFixtures.allReadyResponders(nodeName: nodeName),
            serviceAccountResponses: [
                .http(statusCode: 404, body: nil),  // attempt 1: not yet created
                .http(statusCode: 404, body: nil),  // attempt 2: not yet created
                .http(statusCode: 200, body: nil),  // attempt 3: created
            ]
        )

        nonisolated(unsafe) var events: [ReadinessProgress] = []
        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .seconds(60),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        let result = await waiter.wait { events.append($0) }

        #expect(result.success, "should be success=true when SA is eventually created")

        // serviceAccountWaiting comes after componentReady
        let firstSAWaitIdx = events.firstIndex {
            if case .serviceAccountWaiting = $0 { return true } else { return false }
        }
        let lastComponentIdx = events.indices.last {
            if case .componentReady = events[$0] { return true } else { return false }
        }
        if let saIdx = firstSAWaitIdx, let compIdx = lastComponentIdx {
            #expect(compIdx < saIdx, "serviceAccountWaiting should come after componentReady")
        } else {
            Issue.record("serviceAccountWaiting / componentReady events were not both present")
        }

        // defaultServiceAccountReady fires last
        let hasSAReady = events.contains {
            if case .defaultServiceAccountReady = $0 { return true } else { return false }
        }
        #expect(hasSAReady, "defaultServiceAccountReady event should fire")
    }

    @Test("Phase C timeout: SA is never created → success=false (CP is Ready)")
    func phaseCServiceAccountTimeout() async {
        // Phase A/B succeed immediately but default SA returns 404 forever.
        let client = PathRoutedHealthClient(
            healthResponses: [.http(statusCode: 200, body: nil)],
            podResponders: PodFixtures.allReadyResponders(nodeName: nodeName),
            serviceAccountResponses: [.http(statusCode: 404, body: nil)]
        )

        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .milliseconds(300),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        let result = await waiter.wait { _ in }

        #expect(!result.success, "should be success=false when SA is never created")
        // CP components themselves were Ready so notReady remains empty
        #expect(result.notReady.isEmpty, "CP components are all Ready because Phase B was passed")
    }
}

// MARK: - ControlPlaneComponent Tests

@Suite("ControlPlaneComponent")
struct ControlPlaneComponentTests {

    @Test("allCases contains 5 components")
    func allCasesCount() {
        #expect(ControlPlaneComponent.allCases.count == 5)
    }

    @Test("staticPodName matches rawValue")
    func staticPodName() {
        for component in ControlPlaneComponent.allCases {
            #expect(component.staticPodName == component.rawValue)
        }
    }

    @Test("description matches rawValue")
    func description() {
        for component in ControlPlaneComponent.allCases {
            #expect(component.description == component.rawValue)
        }
    }

    @Test("mirror pod name has the format <component>-<nodeName>")
    func mirrorPodName() {
        let nodeName = "my-node"
        for component in ControlPlaneComponent.allCases {
            let expected = "\(component.rawValue)-\(nodeName)"
            let actual = "\(component.staticPodName)-\(nodeName)"
            #expect(actual == expected)
        }
    }
}
