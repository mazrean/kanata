// StaticPodIntegrationTests — PodController × StaticPodEventSource integration tests
//
// Uses FakeStaticPodSource to verify that static pod events (upserted/removed)
// flow into PodController's reconcile.
// Also confirms that static pod execution is not blocked when the apiserver
// is absent (FakePodClient + FakeMirrorPodClient).

import Foundation
import KanataCore
import Logging
import PodRuntime
import StaticPodSource
import SwiftkubeClient
import SwiftkubeModel
import Testing

@testable import PodController

// MARK: - FakeStaticPodSource

/// StaticPodEventSource implementation for testing. Allows manual injection of events.
final class FakeStaticPodSource: StaticPodEventSource, @unchecked Sendable {
    private let _continuation: AsyncStream<StaticPodEvent>.Continuation
    public let events: AsyncStream<StaticPodEvent>

    init() {
        let (stream, continuation) = AsyncStream<StaticPodEvent>.makeStream()
        self.events = stream
        self._continuation = continuation
    }

    /// Inject a static pod event from a test.
    func yield(_ event: StaticPodEvent) {
        _continuation.yield(event)
    }

    func finish() {
        _continuation.finish()
    }
}

// MARK: - FakeMirrorPodClient

/// MirrorPodClient for testing. Records create/delete calls. Can simulate an absent apiserver.
final class FakeMirrorPodClient: MirrorPodClient, @unchecked Sendable {
    var createdPods: [core.v1.Pod] = []
    var deletedPodNames: [String] = []
    /// When true, createPod throws (simulates an absent apiserver).
    var shouldThrowOnCreate: Bool = false
    /// Number of remaining times createPod will throw. Switches to success when it reaches 0.
    var failsRemaining: Int = 0
    /// podClient that reflects the mirror pod on successful creation (mimics real apiserver behavior:
    /// after a successful create, the pod becomes retrievable via getPod).
    weak var backingPodClient: FakePodClient?

    func createPod(namespace: String, _ pod: core.v1.Pod) async throws -> core.v1.Pod {
        if shouldThrowOnCreate {
            throw URLError(.cannotConnectToHost)
        }
        if failsRemaining > 0 {
            failsRemaining -= 1
            throw URLError(.cannotConnectToHost)
        }
        createdPods.append(pod)
        // Successful create = reached the apiserver. The real apiserver assigns a resourceVersion
        // on create, so we mimic that by assigning one before storing
        // (updatePodStatus returns early without a resourceVersion, so this is required for production fidelity).
        var stored = pod
        if stored.metadata?.resourceVersion == nil {
            stored.metadata?.resourceVersion = "1"
        }
        backingPodClient?.injectPod(stored)
        return stored
    }

    func deletePod(namespace: String, name: String) async throws {
        deletedPodNames.append(name)
    }
}

// MARK: - Helpers

private func makeStaticPod(
    uid: String = "static-uid",
    name: String = "etcd",
    namespace: String = "kube-system"
) -> core.v1.Pod {
    core.v1.Pod(
        metadata: meta.v1.ObjectMeta(
            annotations: [
                "kanata.io/static-pod": "true",
                "kanata.io/static-pod-ip": "192.168.200.2"
            ],
            name: name,
            namespace: namespace,
            resourceVersion: "1",
            uid: uid
        ),
        spec: core.v1.PodSpec(
            containers: [core.v1.Container(image: "registry.k8s.io/etcd:3.5.10-0", name: "etcd")],
            nodeName: "kanata-test"
        )
    )
}

private func makeControllerWithStaticPod(
    staticPodSource: FakeStaticPodSource,
    mirrorPodClient: FakeMirrorPodClient? = nil,
    podRuntime: FakePodRuntime? = nil
) -> PodController {
    let config = KanataConfig(nodeName: "kanata-test", kubeconfigPath: "/dev/null")
    let podClient = FakePodClient()
    let eventClient = FakeEventClient()
    let rawClient = NoopRawRestClient()
    let rt = podRuntime ?? FakePodRuntime()
    let resolver = Resolver(
        configMapClient: FakeConfigMapClient(),
        secretClient: FakeSecretClient(),
        runDir: "/tmp/kanata-static-\(UUID().uuidString)",
        nodeName: "kanata-test",
        logger: Logger(label: "test.resolver")
    )
    return PodController(
        config: config,
        podClient: podClient,
        eventClient: eventClient,
        rawRestClient: rawClient,
        podRuntime: rt,
        resolver: resolver,
        nodeNetworkContext: NodeNetworkContext(gatewayIP: "192.168.64.5", gatewayUID: "kanata-gateway-test"),
        staticPodSource: staticPodSource,
        mirrorPodClient: mirrorPodClient,
        logger: Logger(label: "test.static")
    )
}

// MARK: - StaticPodIntegrationTests

@Suite("PodController+StaticPod")
struct StaticPodIntegrationTests {

    @Test("upserted event → PodRuntime.startPod is called")
    func testUpsertedEventStartsPod() async throws {
        let source = FakeStaticPodSource()
        let runtime = FakePodRuntime()
        let controller = makeControllerWithStaticPod(
            staticPodSource: source,
            podRuntime: runtime
        )

        let task = Task {
            try? await controller.start()
        }
        defer { task.cancel() }

        // Wait briefly for the controller's static pod loop to start
        try await Task.sleep(for: .milliseconds(100))

        // Inject a static pod event
        let pod = makeStaticPod(uid: "etcd-uid", name: "etcd")
        source.yield(.upserted(pod))

        // Wait for reconcile to run
        try await Task.sleep(for: .milliseconds(300))

        #expect(
            runtime.startedPods.contains("etcd-uid"),
            "PodRuntime.startPod was not called for the upserted event")
    }

    @Test("removed event → PodRuntime.stopPod is called")
    func testRemovedEventStopsPod() async throws {
        let source = FakeStaticPodSource()
        let runtime = FakePodRuntime()
        // Pre-set Running state
        runtime.statuses["etcd-rm-uid"] = PodRuntimeStatus(
            podUID: "etcd-rm-uid", phase: "Running", podIP: "192.168.200.2"
        )

        let controller = makeControllerWithStaticPod(
            staticPodSource: source,
            podRuntime: runtime
        )

        let task = Task {
            try? await controller.start()
        }
        defer { task.cancel() }

        try await Task.sleep(for: .milliseconds(100))

        source.yield(.removed(uid: "etcd-rm-uid"))

        try await Task.sleep(for: .milliseconds(300))

        #expect(
            runtime.stoppedPods.contains("etcd-rm-uid"),
            "PodRuntime.stopPod was not called for the removed event")
    }

    @Test("static pod can start even without apiserver (mirror pod errors do not block)")
    func testStaticPodStartsWithoutAPIServer() async throws {
        let source = FakeStaticPodSource()
        let runtime = FakePodRuntime()
        let mirrorClient = FakeMirrorPodClient()
        // Simulate absent apiserver: createPod throws
        mirrorClient.shouldThrowOnCreate = true

        let controller = makeControllerWithStaticPod(
            staticPodSource: source,
            mirrorPodClient: mirrorClient,
            podRuntime: runtime
        )

        let task = Task {
            try? await controller.start()
        }
        defer { task.cancel() }

        try await Task.sleep(for: .milliseconds(100))

        let pod = makeStaticPod(uid: "apiless-uid", name: "etcd")
        source.yield(.upserted(pod))

        // Allow extra time for the mirror pod create failure to propagate
        try await Task.sleep(for: .milliseconds(500))

        // static pod should be running (mirror pod error should not block)
        #expect(
            runtime.startedPods.contains("apiless-uid"),
            "static pod should be startable even without an apiserver")
    }

    @Test("consecutive upserted → removed events → stop is called after start")
    func testUpsertThenRemove() async throws {
        let source = FakeStaticPodSource()
        let runtime = FakePodRuntime()

        let controller = makeControllerWithStaticPod(
            staticPodSource: source,
            podRuntime: runtime
        )

        let task = Task {
            try? await controller.start()
        }
        defer { task.cancel() }

        try await Task.sleep(for: .milliseconds(100))

        let pod = makeStaticPod(uid: "seq-uid", name: "kube-scheduler")
        source.yield(.upserted(pod))
        // Wait for startPod to complete
        try await Task.sleep(for: .milliseconds(300))

        source.yield(.removed(uid: "seq-uid"))
        try await Task.sleep(for: .milliseconds(300))

        #expect(
            runtime.startedPods.contains("seq-uid"),
            "start was not called")
        #expect(
            runtime.stoppedPods.contains("seq-uid"),
            "stop was not called")
    }

    @Test("mirror pod is POSTed on a best-effort basis")
    func testMirrorPodCreated() async throws {
        let source = FakeStaticPodSource()
        let runtime = FakePodRuntime()
        let mirrorClient = FakeMirrorPodClient()

        let controller = makeControllerWithStaticPod(
            staticPodSource: source,
            mirrorPodClient: mirrorClient,
            podRuntime: runtime
        )

        let task = Task {
            try? await controller.start()
        }
        defer { task.cancel() }

        try await Task.sleep(for: .milliseconds(100))

        let pod = makeStaticPod(uid: "mirror-uid", name: "etcd")
        source.yield(.upserted(pod))

        // Wait a bit longer since mirror pod creation runs in a background Task
        try await Task.sleep(for: .milliseconds(600))

        #expect(
            !mirrorClient.createdPods.isEmpty,
            "mirror pod was not POSTed")
        // Verify the mirror pod name is in <static-pod-name>-<nodeName> format
        let mirrorName = mirrorClient.createdPods.first?.metadata?.name ?? ""
        #expect(
            mirrorName == "etcd-kanata-test",
            "mirror pod name is invalid: '\(mirrorName)'")
    }

    // MARK: - Unit tests for the apiserverPodName helper

    @Test("apiserverPodName: non-static pod → returns the local name unchanged")
    func testApiserverPodNameNonStatic() async throws {
        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                name: "nginx",
                namespace: "default",
                uid: "uid-ns"
            ),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "nginx", name: "nginx")]
            )
        )
        let controller = makeControllerWithStaticPod(staticPodSource: FakeStaticPodSource())
        let resolved = await controller.apiserverPodNameForTest(pod)
        #expect(resolved == "nginx", "non-static pod should return its own name unchanged: \(String(describing: resolved))")
    }

    @Test("apiserverPodName: static pod → returns mirror name")
    func testApiserverPodNameStatic() async throws {
        let pod = makeStaticPod(uid: "etcd-uid", name: "etcd")
        let controller = makeControllerWithStaticPod(staticPodSource: FakeStaticPodSource())
        let resolved = await controller.apiserverPodNameForTest(pod)
        #expect(
            resolved == "etcd-kanata-test",
            "static pod should return mirror name <name>-<nodeName>: \(String(describing: resolved))")
    }

    @Test("apiserverPodName: pod already has mirror name (suffix -<nodeName>) → returns it idempotently")
    func testApiserverPodNameIdempotent() async throws {
        // mirror pod inherits kanata.io/static-pod: "true" but the name is already the mirror name
        let mirrorPod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                annotations: [
                    "kanata.io/static-pod": "true",
                    "kubernetes.io/config.mirror": "some-uid"
                ],
                name: "etcd-kanata-test",  // already the mirror name
                namespace: "kube-system",
                uid: "mirror-uid"
            ),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "registry.k8s.io/etcd:3.5.10-0", name: "etcd")]
            )
        )
        let controller = makeControllerWithStaticPod(staticPodSource: FakeStaticPodSource())
        let resolved = await controller.apiserverPodNameForTest(mirrorPod)
        #expect(
            resolved == "etcd-kanata-test",
            "when already a mirror name, should return it as-is without double-appending: \(String(describing: resolved))")
    }

    // MARK: - Verify that updatePodStatus uses the mirror name PUT path

    @Test("status PUT for a static pod is sent to the mirror name path")
    func testStaticPodStatusPutUsesMirrorName() async throws {
        // RawRestClient that records PUT paths
        final class PathTrackingRestClient: RawRestClient, @unchecked Sendable {
            var putPaths: [String] = []
            func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
                RawRestResponse(statusCode: 200, body: nil)
            }
            func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
                putPaths.append(path)
                return RawRestResponse(statusCode: 200, body: nil)
            }
            func post(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
                RawRestResponse(statusCode: 201, body: nil)
            }
            func patch(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
                RawRestResponse(statusCode: 200, body: nil)
            }
        }

        let pathClient = PathTrackingRestClient()
        let source = FakeStaticPodSource()
        let runtime = FakePodRuntime()

        // Set up a FakePodClient that returns the mirror pod from getPod
        let podClient = FakePodClient()
        let mirrorPod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                annotations: [
                    "kanata.io/static-pod": "true",
                    "kanata.io/static-pod-ip": "192.168.200.2",
                    "kubernetes.io/config.mirror": "etcd-stable-uid"
                ],
                name: "etcd-kanata-test",
                namespace: "kube-system",
                resourceVersion: "1",
                uid: "etcd-uid"
            ),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "registry.k8s.io/etcd:3.5.10-0", name: "etcd")],
                nodeName: "kanata-test"
            )
        )
        podClient.injectPod(mirrorPod)

        let config = KanataConfig(nodeName: "kanata-test", kubeconfigPath: "/dev/null")
        let resolver = Resolver(
            configMapClient: FakeConfigMapClient(),
            secretClient: FakeSecretClient(),
            runDir: "/tmp/kanata-mirrorput-\(UUID().uuidString)",
            nodeName: "kanata-test",
            logger: Logger(label: "test.resolver")
        )
        let controller = PodController(
            config: config,
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: pathClient,
            podRuntime: runtime,
            resolver: resolver,
            nodeNetworkContext: NodeNetworkContext(gatewayIP: "192.168.64.5", gatewayUID: "kanata-gateway-test"),
            staticPodSource: source,
            logger: Logger(label: "test.mirrorput")
        )

        let task = Task { try? await controller.start() }
        defer { task.cancel() }

        try await Task.sleep(for: .milliseconds(100))

        // Inject the static pod using the local name ("etcd")
        let staticPod = makeStaticPod(uid: "etcd-uid", name: "etcd")
        source.yield(.upserted(staticPod))

        // Wait for startPod + updatePodStatus to complete
        let deadline = ContinuousClock().now + .seconds(5)
        while ContinuousClock().now < deadline {
            if !pathClient.putPaths.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        // Verify the PUT path uses the mirror name ("/api/v1/namespaces/kube-system/pods/etcd-kanata-test/status")
        let statusPaths = pathClient.putPaths.filter { $0.hasSuffix("/status") }
        #expect(!statusPaths.isEmpty, "status PUT was not issued")
        for path in statusPaths {
            #expect(
                path.contains("/pods/etcd-kanata-test/status"),
                "status PUT is not using the mirror name path: \(path)"
            )
            #expect(
                !path.contains("/pods/etcd/status"),
                "status PUT is using the local name path instead: \(path)"
            )
        }
    }

    @Test("FakeStaticPodSource: events stream returns events in order")
    func testFakeStaticPodSourceOrder() async throws {
        let source = FakeStaticPodSource()

        let pod1 = makeStaticPod(uid: "uid-1", name: "etcd")
        let pod2 = makeStaticPod(uid: "uid-2", name: "kube-apiserver")

        source.yield(.upserted(pod1))
        source.yield(.upserted(pod2))
        source.yield(.removed(uid: "uid-1"))
        source.finish()

        var received: [StaticPodEvent] = []
        for await event in source.events {
            received.append(event)
        }

        #expect(received.count == 3)

        if case .upserted(let pod) = received[0] {
            #expect(pod.metadata?.uid == "uid-1")
        } else {
            Issue.record("first event is not upserted")
        }
        if case .upserted(let pod) = received[1] {
            #expect(pod.metadata?.uid == "uid-2")
        } else {
            Issue.record("second event is not upserted")
        }
        if case .removed(let uid) = received[2] {
            #expect(uid == "uid-1")
        } else {
            Issue.record("third event is not removed")
        }
    }
}

// MARK: - MirrorPodRetryTests
//
// Verifies the retry logic of ensureMirrorPodWithStatus.
// In a scenario where createPod fails the first K times and then succeeds,
// confirms that the mirror pod is eventually POSTed and the status PUT (mirror name path) is called.
// Backoff sleeps are replaced with injected short intervals.

@Suite("PodController+MirrorPodRetry")
struct MirrorPodRetryTests {

    /// Scenario where mirror pod creation fails the first 2 times and succeeds on the 3rd try.
    /// Confirms that the mirror pod is eventually POSTed and the status PUT is sent to the mirror name path.
    @Test("createPod fails first 2 times → mirror pod creation and status PUT succeed after retries")
    func testMirrorPodCreatedAfterRetries() async throws {
        // RawRestClient that records PUT paths
        final class PathTrackingRestClient: RawRestClient, @unchecked Sendable {
            var putPaths: [String] = []
            func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
                RawRestResponse(statusCode: 200, body: nil)
            }
            func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
                putPaths.append(path)
                return RawRestResponse(statusCode: 200, body: nil)
            }
            func post(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
                RawRestResponse(statusCode: 201, body: nil)
            }
            func patch(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
                RawRestResponse(statusCode: 200, body: nil)
            }
        }

        let source = FakeStaticPodSource()
        let runtime = FakePodRuntime()
        // Pre-set runtime status to Running (so getPodStatus returns Running).
        runtime.statuses["retry-etcd-uid"] = PodRuntimeStatus(
            podUID: "retry-etcd-uid", phase: "Running", podIP: "192.168.200.2"
        )
        let mirrorClient = FakeMirrorPodClient()
        // createPod throws for the first 2 attempts (simulates apiserver starting up).
        mirrorClient.failsRemaining = 2

        let pathClient = PathTrackingRestClient()

        // Mimic real apiserver behavior: do not pre-inject; reflect into store only when createPod succeeds.
        // This means getPod returns 404 before create succeeds and becomes retrievable after,
        // allowing us to verify the flow: "retry create success → mirror pod exists → status PUT (mirror name)".
        let podClient = FakePodClient()
        mirrorClient.backingPodClient = podClient

        let config = KanataConfig(nodeName: "kanata-test", kubeconfigPath: "/dev/null")
        let resolver = Resolver(
            configMapClient: FakeConfigMapClient(),
            secretClient: FakeSecretClient(),
            runDir: "/tmp/kanata-retry-\(UUID().uuidString)",
            nodeName: "kanata-test",
            logger: Logger(label: "test.resolver")
        )
        let controller = PodController(
            config: config,
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: pathClient,
            podRuntime: runtime,
            resolver: resolver,
            nodeNetworkContext: NodeNetworkContext(gatewayIP: "192.168.64.5", gatewayUID: "kanata-gateway-test"),
            staticPodSource: source,
            mirrorPodClient: mirrorClient,
            logger: Logger(label: "test.retry")
        )

        let task = Task { try? await controller.start() }
        defer { task.cancel() }

        // Wait for the static pod loop to start
        try await Task.sleep(for: .milliseconds(100))

        // Inject the static pod (uid must match the mirror pod's uid)
        let staticPod = makeStaticPod(uid: "retry-etcd-uid", name: "etcd")
        source.yield(.upserted(staticPod))

        // Wait for ensureMirrorPodWithStatus to make 3 attempts.
        // To keep test time short, short intervals (10ms × 5) could be injected, but
        // retryIntervals is internal to the method, so we simply wait long enough here.
        // Max 10 s: with failsRemaining=2, the 3rd attempt (0-indexed: attempt 2) should
        // complete within the backoff of 2s + 4s = 6s.
        let deadline = ContinuousClock().now + .seconds(10)
        while ContinuousClock().now < deadline {
            if !mirrorClient.createdPods.isEmpty { break }
            try await Task.sleep(for: .milliseconds(100))
        }

        // mirror pod should have been POSTed (got through failsRemaining=2 and succeeded)
        #expect(
            !mirrorClient.createdPods.isEmpty,
            "mirror pod was not POSTed after retries")

        // status PUT should have been sent to the mirror name path
        // updatePodStatus PUTs after getPod succeeds, so wait briefly for pathClient.putPaths to be updated
        let putDeadline = ContinuousClock().now + .seconds(3)
        while ContinuousClock().now < putDeadline {
            if !pathClient.putPaths.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        let statusPaths = pathClient.putPaths.filter { $0.hasSuffix("/status") }
        #expect(!statusPaths.isEmpty, "status PUT was not issued")
        let mirrorNamePath = statusPaths.first { $0.contains("/pods/etcd-kanata-test/status") }
        #expect(
            mirrorNamePath != nil,
            "status PUT is not using the mirror name path. actual paths: \(statusPaths)")
    }

    /// Scenario where createPod fails once and succeeds on the 2nd try.
    /// Confirms that the mirror pod is created before the status PUT is called.
    @Test("createPod fails once → succeeds on 2nd try, status PUT is called with mirror name")
    func testMirrorPodCreatedAfterSingleRetry() async throws {
        final class CountingRestClient: RawRestClient, @unchecked Sendable {
            var statusPutCount = 0
            var putPaths: [String] = []
            func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
                RawRestResponse(statusCode: 200, body: nil)
            }
            func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
                if path.hasSuffix("/status") {
                    statusPutCount += 1
                    putPaths.append(path)
                }
                return RawRestResponse(statusCode: 200, body: nil)
            }
            func post(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
                RawRestResponse(statusCode: 201, body: nil)
            }
            func patch(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
                RawRestResponse(statusCode: 200, body: nil)
            }
        }

        let source = FakeStaticPodSource()
        let runtime = FakePodRuntime()
        runtime.statuses["single-retry-uid"] = PodRuntimeStatus(
            podUID: "single-retry-uid", phase: "Running", podIP: "192.168.200.3"
        )
        let mirrorClient = FakeMirrorPodClient()
        mirrorClient.failsRemaining = 1  // Only the first attempt fails

        let restClient = CountingRestClient()

        // Do not pre-inject; reflect into store only when createPod succeeds (real apiserver behavior).
        let podClient = FakePodClient()
        mirrorClient.backingPodClient = podClient

        let config = KanataConfig(nodeName: "kanata-test", kubeconfigPath: "/dev/null")
        let resolver = Resolver(
            configMapClient: FakeConfigMapClient(),
            secretClient: FakeSecretClient(),
            runDir: "/tmp/kanata-singleretry-\(UUID().uuidString)",
            nodeName: "kanata-test",
            logger: Logger(label: "test.resolver")
        )
        let controller = PodController(
            config: config,
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: restClient,
            podRuntime: runtime,
            resolver: resolver,
            nodeNetworkContext: NodeNetworkContext(gatewayIP: "192.168.64.5", gatewayUID: "kanata-gateway-test"),
            staticPodSource: source,
            mirrorPodClient: mirrorClient,
            logger: Logger(label: "test.singleretry")
        )

        let task = Task { try? await controller.start() }
        defer { task.cancel() }

        try await Task.sleep(for: .milliseconds(100))

        let staticPod = makeStaticPod(uid: "single-retry-uid", name: "kube-scheduler")
        source.yield(.upserted(staticPod))

        // With failsRemaining=1, the 2nd attempt (backoff 2s) is expected to succeed. Wait up to 8 s.
        let deadline = ContinuousClock().now + .seconds(8)
        while ContinuousClock().now < deadline {
            if !mirrorClient.createdPods.isEmpty { break }
            try await Task.sleep(for: .milliseconds(100))
        }

        #expect(
            !mirrorClient.createdPods.isEmpty,
            "mirror pod was not POSTed on retry after 1 failure")

        // Confirm status PUT was sent to the mirror name path
        let putDeadline = ContinuousClock().now + .seconds(3)
        while ContinuousClock().now < putDeadline {
            if restClient.statusPutCount > 0 { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(restClient.statusPutCount > 0, "status PUT was not issued")
        let mirrorPath = restClient.putPaths.first { $0.contains("/pods/kube-scheduler-kanata-test/status") }
        #expect(
            mirrorPath != nil,
            "status PUT is not using the mirror name path. actual: \(restClient.putPaths)")
    }
}
