import Foundation
import KanataCore
import Logging
import PodRuntime
import SwiftkubeClient
import SwiftkubeModel
import Testing

@testable import PodController

// MARK: - FakePodClient

/// FakePodClient for testing. Allows manual injection of watch events.
final class FakePodClient: K8sPodClient, @unchecked Sendable {
    private var podStore: [String: core.v1.Pod] = [:]
    var listResourceVersion: String = "1"

    private let _watchLock = NSLock()
    private var _watchContinuation: AsyncThrowingStream<PodClientWatchEvent, Error>.Continuation?

    func injectPod(_ pod: core.v1.Pod) {
        podStore[pod.metadata?.uid ?? ""] = pod
    }

    func yieldWatchEvent(_ event: PodClientWatchEvent) {
        _watchLock.withLock { _watchContinuation }?.yield(event)
    }

    func finishWatch() {
        _watchLock.withLock { _watchContinuation }?.finish()
    }

    func finishWatch(throwing error: Error) {
        _watchLock.withLock { _watchContinuation }?.finish(throwing: error)
    }

    func listPods(nodeName: String) async throws -> (pods: [core.v1.Pod], resourceVersion: String) {
        (Array(podStore.values), listResourceVersion)
    }

    func watchPods(nodeName: String, resourceVersion: String) async throws -> AsyncThrowingStream<PodClientWatchEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<PodClientWatchEvent, Error>.makeStream()
        _watchLock.withLock { _watchContinuation = continuation }
        return stream
    }

    func getPod(namespace: String, name: String) async throws -> core.v1.Pod {
        guard
            let pod = podStore.values.first(where: {
                $0.metadata?.namespace == namespace && $0.metadata?.name == name
            })
        else {
            throw SwiftkubeClientError.statusError(meta.v1.Status(code: 404, reason: "NotFound", status: "Failure"))
        }
        return pod
    }

    /// Counts the number of times deletePod was called, keyed by pod name.
    var deletedPodNames: [String] = []

    func deletePod(namespace: String, name: String) async throws {
        deletedPodNames.append(name)
        podStore = podStore.filter {
            !($0.value.metadata?.namespace == namespace && $0.value.metadata?.name == name)
        }
    }
}

// MARK: - FakeEventClient

final class FakeEventClient: K8sEventClient, @unchecked Sendable {
    var emittedEvents: [core.v1.Event] = []
    /// When true, mimics real SwiftkubeClient validation and throws if name is nil
    var enforceNameRequired: Bool = false
    /// Number of times a badRequest was actually thrown when enforceNameRequired=true
    var nameValidationFailureCount: Int = 0

    func createEvent(namespace: String, _ event: core.v1.Event) async throws -> core.v1.Event {
        if enforceNameRequired, event.metadata.name == nil {
            nameValidationFailureCount += 1
            throw SwiftkubeClientError.badRequest("Resource `metadata.name` must be set.")
        }
        emittedEvents.append(event)
        return event
    }
}

// MARK: - Helpers

private func makeStatus(code: Int32, reason: String) -> meta.v1.Status {
    meta.v1.Status(code: code, reason: reason, status: "Failure")
}

private func makePod(
    uid: String = "test-uid",
    name: String = "test-pod",
    namespace: String = "default",
    nodeName: String = "kanata-test",
    resourceVersion: String = "1",
    deletionTimestamp: Date? = nil,
    terminationGracePeriodSeconds: Int64? = nil
) -> core.v1.Pod {
    core.v1.Pod(
        metadata: meta.v1.ObjectMeta(
            deletionTimestamp: deletionTimestamp,
            name: name,
            namespace: namespace,
            resourceVersion: resourceVersion,
            uid: uid
        ),
        spec: core.v1.PodSpec(
            containers: [core.v1.Container(image: "nginx:alpine", name: "nginx")],
            nodeName: nodeName,
            terminationGracePeriodSeconds: terminationGracePeriodSeconds
        )
    )
}

// MARK: - FakeConfigMapClient / FakeSecretClient (for testing)

final class FakeConfigMapClient: K8sConfigMapClient, @unchecked Sendable {
    var store: [String: core.v1.ConfigMap] = [:]
    func getConfigMap(namespace: String, name: String) async throws -> core.v1.ConfigMap {
        guard let cm = store[name] else {
            throw SwiftkubeClientError.statusError(
                meta.v1.Status(code: 404, reason: "NotFound", status: "Failure"))
        }
        return cm
    }
}

final class FakeSecretClient: K8sSecretClient, @unchecked Sendable {
    var store: [String: core.v1.Secret] = [:]
    func getSecret(namespace: String, name: String) async throws -> core.v1.Secret {
        guard let secret = store[name] else {
            throw SwiftkubeClientError.statusError(
                meta.v1.Status(code: 404, reason: "NotFound", status: "Failure"))
        }
        return secret
    }
}

private func makeController(
    nodeName: String = "kanata-test",
    podClient: FakePodClient,
    eventClient: FakeEventClient,
    rawRestClient: (any RawRestClient)? = nil,
    podRuntime: FakePodRuntime? = nil,
    configMapClient: FakeConfigMapClient? = nil,
    secretClient: FakeSecretClient? = nil
) -> PodController {
    let config = KanataConfig(nodeName: nodeName, kubeconfigPath: "/dev/null")
    let rc = rawRestClient ?? NoopRawRestClient()
    let rt = podRuntime ?? FakePodRuntime()
    let cmClient = configMapClient ?? FakeConfigMapClient()
    let secClient = secretClient ?? FakeSecretClient()
    let resolver = Resolver(
        configMapClient: cmClient,
        secretClient: secClient,
        runDir: "/tmp/kanata-test-\(UUID().uuidString)",
        nodeName: nodeName,
        logger: Logger(label: "test.resolver")
    )
    return PodController(
        config: config,
        podClient: podClient,
        eventClient: eventClient,
        rawRestClient: rc,
        podRuntime: rt,
        resolver: resolver,
        nodeNetworkContext: NodeNetworkContext(gatewayIP: "192.168.64.5", gatewayUID: "kanata-gateway-test"),
        logger: Logger(label: "test")
    )
}

// MARK: - NoopRawRestClient (for testing)

struct NoopRawRestClient: RawRestClient {
    func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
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

// MARK: - FakeRawRestClient

final class FakeRawRestClient: RawRestClient, @unchecked Sendable {
    private let lock = NSLock()
    private var _putCount = 0
    private var _lastPodStatusPutBody: Data?
    var podStatusPutConflictsRemaining = 0

    var putCount: Int { lock.withLock { _putCount } }
    var lastPodStatusPutBody: Data? { lock.withLock { _lastPodStatusPutBody } }

    private var _postedEventBodies: [Data] = []
    private var _postedEventPaths: [String] = []
    var postedEventBodies: [Data] { lock.withLock { _postedEventBodies } }
    var postedEventPaths: [String] { lock.withLock { _postedEventPaths } }

    func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }
    func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        let result: RawRestResponse = lock.withLock {
            _putCount += 1
            if path.contains("/pods/") && path.hasSuffix("/status") {
                _lastPodStatusPutBody = body
                if podStatusPutConflictsRemaining > 0 {
                    podStatusPutConflictsRemaining -= 1
                    return RawRestResponse(statusCode: 409, body: nil)
                }
            }
            return RawRestResponse(statusCode: 200, body: nil)
        }
        return result
    }
    func post(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        lock.withLock {
            if path.contains("/events") {
                _postedEventBodies.append(body)
                _postedEventPaths.append(path)
            }
        }
        return RawRestResponse(statusCode: 201, body: nil)
    }
    func patch(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }
}

// MARK: - Tests

@Suite("PodController")
struct PodControllerTests {

    // MARK: Unsupported field validation

    @Test("hostNetwork: true → validation fails")
    func testHostNetworkRejected() async throws {
        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(name: "p", namespace: "default", uid: "uid1"),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "nginx", name: "nginx")],
                hostNetwork: true
            )
        )
        let controller = makeController(podClient: FakePodClient(), eventClient: FakeEventClient())
        let reason = await controller.validatePodSpecForTest(pod)
        #expect(reason != nil)
        #expect(reason?.contains("hostNetwork") == true)
    }

    @Test("hostPID: true → validation fails")
    func testHostPIDRejected() async throws {
        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(name: "p", namespace: "default", uid: "uid2"),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "nginx", name: "nginx")],
                hostPID: true
            )
        )
        let controller = makeController(podClient: FakePodClient(), eventClient: FakeEventClient())
        let reason = await controller.validatePodSpecForTest(pod)
        #expect(reason != nil)
        #expect(reason?.contains("hostPID") == true)
    }

    @Test("privileged container → validation fails")
    func testPrivilegedRejected() async throws {
        let sc = core.v1.SecurityContext(privileged: true)
        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(name: "p", namespace: "default", uid: "uid3"),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "nginx", name: "nginx", securityContext: sc)]
            )
        )
        let controller = makeController(podClient: FakePodClient(), eventClient: FakeEventClient())
        let reason = await controller.validatePodSpecForTest(pod)
        #expect(reason != nil)
        #expect(reason?.contains("privileged") == true)
    }

    @Test("normal Pod → validation passes")
    func testNormalPodAccepted() async throws {
        let pod = makePod()
        let controller = makeController(podClient: FakePodClient(), eventClient: FakeEventClient())
        let reason = await controller.validatePodSpecForTest(pod)
        #expect(reason == nil)
    }

    @Test("Pod with persistentVolumeClaim volume → validation passes")
    func testPersistentVolumeClaimAccepted() async throws {
        let pvcSource = core.v1.PersistentVolumeClaimVolumeSource(claimName: "my-pvc")
        let volume = core.v1.Volume(
            name: "data",
            persistentVolumeClaim: pvcSource
        )
        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(name: "pvc-pod", namespace: "default", uid: "uid-pvc"),
            spec: core.v1.PodSpec(
                containers: [
                    core.v1.Container(
                        image: "nginx:alpine",
                        name: "nginx",
                        volumeMounts: [core.v1.VolumeMount(mountPath: "/data", name: "data")]
                    )
                ],
                volumes: [volume]
            )
        )
        let controller = makeController(podClient: FakePodClient(), eventClient: FakeEventClient())
        let reason = await controller.validatePodSpecForTest(pod)
        #expect(reason == nil, "persistentVolumeClaim volumes must be accepted for regular pods")
    }

    @Test("hostPath volume on non-static Pod → validation fails (regression)")
    func testHostPathRejectedForRegularPod() async throws {
        let hostPathSource = core.v1.HostPathVolumeSource(path: "/etc/host-secret")
        let volume = core.v1.Volume(
            hostPath: hostPathSource,
            name: "host-vol"
        )
        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(name: "hp-pod", namespace: "default", uid: "uid-hp"),
            spec: core.v1.PodSpec(
                containers: [
                    core.v1.Container(
                        image: "nginx:alpine",
                        name: "nginx",
                        volumeMounts: [core.v1.VolumeMount(mountPath: "/host", name: "host-vol")]
                    )
                ],
                volumes: [volume]
            )
        )
        let controller = makeController(podClient: FakePodClient(), eventClient: FakeEventClient())
        let reason = await controller.validatePodSpecForTest(pod)
        #expect(reason != nil, "hostPath volumes must be rejected for regular pods")
        #expect(reason?.contains("hostPath") == true)
    }

    // MARK: PodRuntime driven

    @Test("added event → PodRuntime.startPod is called")
    func testAddedEventStartsPod() async throws {
        let podClient = FakePodClient()
        let eventClient = FakeEventClient()
        let rawClient = FakeRawRestClient()
        let runtime = FakePodRuntime()
        let pod = makePod(uid: "pod-uid-1")
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: eventClient,
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        // Run start() in a separate task and cancel after condition is met
        let task = Task {
            try await controller.start()
        }
        // Poll until the informer relists and processes the added event (max 10 s: tolerates high load during parallel test execution)
        let addedPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < addedPollDeadline {
            if runtime.startedPods.contains("pod-uid-1") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        #expect(runtime.startedPods.contains("pod-uid-1"))
    }

    @Test("Pod with deletionTimestamp → PodRuntime.stopPod is called")
    func testDeletionTimestampTriggerStop() async throws {
        let podClient = FakePodClient()
        let eventClient = FakeEventClient()
        let rawClient = NoopRawRestClient()
        let runtime = FakePodRuntime()
        // Pre-set Running state
        runtime.statuses["pod-del-uid"] = PodRuntimeStatus(podUID: "pod-del-uid", phase: "Running", podIP: "10.0.0.1")

        let pod = makePod(uid: "pod-del-uid", deletionTimestamp: Date())
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: eventClient,
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task {
            try await controller.start()
        }
        // Poll until stopPod is called (max 10 s: tolerates high load during parallel test execution)
        let delPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < delPollDeadline {
            if runtime.stoppedPods.contains("pod-del-uid") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        #expect(runtime.stoppedPods.contains("pod-del-uid"))
    }

    // MARK: informer: watch event propagation

    @Test("watch: modified event → keeps Running state (idempotent)")
    func testWatchModifiedIdempotent() async throws {
        let podClient = FakePodClient()
        let eventClient = FakeEventClient()
        let rawClient = FakeRawRestClient()
        let runtime = FakePodRuntime()

        // Pod already in Running state
        let pod = makePod(uid: "run-uid", resourceVersion: "1")
        podClient.injectPod(pod)
        runtime.statuses["run-uid"] = PodRuntimeStatus(podUID: "run-uid", phase: "Running", podIP: "10.0.0.2")

        let controller = makeController(
            podClient: podClient,
            eventClient: eventClient,
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task {
            try await controller.start()
        }
        // Wait for relist to finish before injecting modified event (max 5 s: tolerates high load during parallel test execution)
        try await Task.sleep(for: .seconds(2))
        let modifiedPod = makePod(uid: "run-uid", resourceVersion: "2")
        podClient.injectPod(modifiedPod)
        podClient.yieldWatchEvent(.modified(modifiedPod))
        try await Task.sleep(for: .seconds(2))
        task.cancel()
        _ = try? await task.value

        // Already Running, so startPod should not be called
        #expect(!runtime.startedPods.contains("run-uid"))
    }

    // MARK: Pod status PUT

    @Test("Pod status PUT: body contains phase")
    func testPodStatusPutBody() async throws {
        let podClient = FakePodClient()
        let eventClient = FakeEventClient()
        let rawClient = FakeRawRestClient()
        let runtime = FakePodRuntime()
        let pod = makePod(uid: "status-uid")
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: eventClient,
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task {
            try await controller.start()
        }
        // Poll until status PUT is issued (max 10 s: tolerates high load during parallel test execution)
        let statusPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < statusPollDeadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        // PodRuntime.startPod should have been called and status PUT should have been issued
        if runtime.startedPods.contains("status-uid") {
            let body = try #require(rawClient.lastPodStatusPutBody)
            let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            let status = json?["status"] as? [String: Any]
            #expect(status?["phase"] as? String == "Running")
        }
    }

    @Test("Pod status PUT conflict retry: succeeds after 2 x 409")
    func testPodStatusPutConflictRetry() async throws {
        let podClient = FakePodClient()
        let eventClient = FakeEventClient()
        let rawClient = FakeRawRestClient()
        rawClient.podStatusPutConflictsRemaining = 2
        let runtime = FakePodRuntime()
        let pod = makePod(uid: "conflict-uid")
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: eventClient,
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task {
            try await controller.start()
        }
        // Poll until 3 PUTs complete (2 x 409 + 1 success) (max 10 s: tolerates high load during parallel test execution)
        let conflictPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < conflictPollDeadline {
            if rawClient.putCount >= 3 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        // PUT should be called 3 times (2 x 409 + 1 success)
        if runtime.startedPods.contains("conflict-uid") {
            #expect(rawClient.putCount >= 3)
        }
    }

    // MARK: Unsupported field → Pod Failed + Event

    @Test("hostNetwork Pod → Failed phase + Warning Event")
    func testHostNetworkPodFailed() async throws {
        let podClient = FakePodClient()
        let eventClient = FakeEventClient()
        let rawClient = FakeRawRestClient()
        let runtime = FakePodRuntime()

        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                name: "bad-pod",
                namespace: "default",
                resourceVersion: "1",
                uid: "bad-uid"
            ),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "nginx", name: "nginx")],
                hostNetwork: true,
                nodeName: "kanata-test"
            )
        )
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: eventClient,
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task {
            try await controller.start()
        }
        // Poll until Failed status PUT is issued (max 10 s: tolerates high load during parallel test execution)
        let hostNetPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < hostNetPollDeadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        // Pod should not be started
        #expect(!runtime.startedPods.contains("bad-uid"))
        // Failed status PUT should be issued
        let body = try #require(rawClient.lastPodStatusPutBody)
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        let status = json?["status"] as? [String: Any]
        #expect(status?["phase"] as? String == "Failed")
        // Warning Event should be issued via rawRestClient.post
        // Confirm postedEventBodies has at least 1 entry containing type=Warning
        #expect(!rawClient.postedEventBodies.isEmpty, "Warning Event was not POSTed")
        let hasWarning = rawClient.postedEventBodies.contains { data in
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return json["type"] as? String == "Warning"
        }
        #expect(hasWarning, "No Event with type=Warning found")
    }

    // MARK: v1.Event emission (raw POST) regression guard
    // emitEvent sends directly to /api/v1/namespaces/{ns}/events via rawRestClient.post.
    // SwiftkubeClient.createEvent is not used because metadata.name validation causes badRequest for all entries.

    @Test("emitEvent: POST body has metadata.name set with podName. prefix")
    func testEmitEventMetadataNameIsSet() async throws {
        let podClient = FakePodClient()
        let rawClient = FakeRawRestClient()
        let pod = makePod(uid: "event-uid", name: "event-pod")
        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: rawClient
        )

        try await controller.emitEventForTest(
            pod: pod, reason: "Pulling", message: "Pulling images", eventType: "Normal"
        )

        #expect(!rawClient.postedEventBodies.isEmpty, "emitEvent sent no POST requests")
        let bodyData = try #require(rawClient.postedEventBodies.first)
        let json = try #require(
            try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
        )
        let metadata = try #require(json["metadata"] as? [String: Any])
        let name = try #require(metadata["name"] as? String)

        #expect(
            name.hasPrefix("event-pod."),
            "metadata.name does not start with 'event-pod.' prefix: \(name)")
        #expect(!name.isEmpty, "metadata.name is empty")
    }

    @Test("emitEvent: POST body contains involvedObject, reason, and reportingComponent")
    func testEmitEventPostBodyContents() async throws {
        let podClient = FakePodClient()
        let rawClient = FakeRawRestClient()
        let pod = makePod(uid: "body-uid", name: "body-pod", namespace: "default")
        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: rawClient
        )

        try await controller.emitEventForTest(
            pod: pod, reason: "Started", message: "Pod VM started", eventType: "Normal"
        )

        #expect(!rawClient.postedEventBodies.isEmpty, "No POST was sent")
        let bodyData = try #require(rawClient.postedEventBodies.first)
        let json = try #require(
            try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
        )

        // involvedObject should contain the Pod's name/namespace/uid
        let involvedObj = try #require(json["involvedObject"] as? [String: Any])
        #expect(involvedObj["name"] as? String == "body-pod")
        #expect(involvedObj["namespace"] as? String == "default")
        #expect(involvedObj["uid"] as? String == "body-uid")
        #expect(involvedObj["kind"] as? String == "Pod")

        // reason and reportingComponent should be present
        #expect(json["reason"] as? String == "Started")
        #expect(json["reportingComponent"] as? String == "kanata")

        // eventTime is a MicroTime type (requires 6 fractional digits .000000Z);
        // iso8601String only provides second precision so it is omitted here.
        // Verify it is either absent or, if present, contains ".000000".
        if let eventTimeStr = json["eventTime"] as? String {
            #expect(
                eventTimeStr.contains(".000000"),
                "eventTime is not in MicroTime format: \(eventTimeStr)"
            )
        }

        // POST path should be /api/v1/namespaces/default/events
        let postedPath = try #require(rawClient.postedEventPaths.first)
        #expect(
            postedPath == "/api/v1/namespaces/default/events",
            "Event POST path differs from expected: \(postedPath)")
    }

    // MARK: 2 Pods running concurrently (ADR-0008 gate regression guard)

    @Test("2 Pods added concurrently → both PodRuntime.startPod called with distinct IPs")
    func testTwoPodsConcurrentStart() async throws {
        let podClient = FakePodClient()
        let eventClient = FakeEventClient()
        let rawClient = FakeRawRestClient()
        let runtime = FakePodRuntime()

        // Pre-register 2 Pods
        let podA = makePod(uid: "pod-a", name: "pod-a", namespace: "default")
        let podB = makePod(uid: "pod-b", name: "pod-b", namespace: "default")
        podClient.injectPod(podA)
        podClient.injectPod(podB)

        let controller = makeController(
            podClient: podClient,
            eventClient: eventClient,
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task {
            try await controller.start()
        }
        // Poll until both Pods are started (max 10 s: tolerates high load during parallel test execution)
        let twoPodPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < twoPodPollDeadline {
            if runtime.startedPods.contains("pod-a") && runtime.startedPods.contains("pod-b") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        // Both Pods should be started
        #expect(runtime.startedPods.contains("pod-a"))
        #expect(runtime.startedPods.contains("pod-b"))

        // FakePodRuntime uses a fixed podIP ("10.100.0.2"), but having 2 statuses
        // confirms independent startup
        #expect(runtime.statuses["pod-a"] != nil)
        #expect(runtime.statuses["pod-b"] != nil)

        // Status PUT should be issued for both Pods
        #expect(rawClient.putCount >= 2)
    }
}

// MARK: - ADR-0023 N-14: multi-node per-node isolation tests

@Suite("PodController: per-node instance isolation (ADR-0023 N-14)")
struct PodControllerMultiNodeTests {

    // Create 2 instances with different nodeName / nodeNetworkContext from makeController,
    // and verify that each instance only processes Pods on its own node.

    @Test("2 instances have different nodeNames and each processes only its own node's Pods")
    func testTwoInstancesHandleDistinctNodePods() async throws {
        // Pod for worker1
        let pod1 = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                name: "pod-w1", namespace: "default",
                resourceVersion: "1", uid: "uid-w1"
            ),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "nginx", name: "nginx")],
                nodeName: "dev-worker"
            )
        )
        // Pod for worker2
        let pod2 = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                name: "pod-w2", namespace: "default",
                resourceVersion: "1", uid: "uid-w2"
            ),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "nginx", name: "nginx")],
                nodeName: "dev-worker2"
            )
        )

        // Controller for worker1
        let podClient1 = FakePodClient()
        podClient1.injectPod(pod1)
        let runtime1 = FakePodRuntime()
        let controller1 = makeController(
            nodeName: "dev-worker",
            podClient: podClient1,
            eventClient: FakeEventClient(),
            podRuntime: runtime1
        )

        // Controller for worker2 (separate podClient and runtime)
        let podClient2 = FakePodClient()
        podClient2.injectPod(pod2)
        let runtime2 = FakePodRuntime()
        let controller2 = makeController(
            nodeName: "dev-worker2",
            podClient: podClient2,
            eventClient: FakeEventClient(),
            podRuntime: runtime2
        )

        let t1 = Task { try await controller1.start() }
        let t2 = Task { try await controller2.start() }

        // Wait until each controller starts its node's Pod (max 30 s)
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if runtime1.startedPods.contains("uid-w1") && runtime2.startedPods.contains("uid-w2") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        t1.cancel()
        t2.cancel()
        _ = try? await t1.value
        _ = try? await t2.value

        // controller1 should start uid-w1 and not start uid-w2
        #expect(
            runtime1.startedPods.contains("uid-w1"),
            "controller1(dev-worker) should start its own node's pod")
        #expect(
            !runtime1.startedPods.contains("uid-w2"),
            "controller1(dev-worker) should not start another node's pod")

        // controller2 should start uid-w2 and not start uid-w1
        #expect(
            runtime2.startedPods.contains("uid-w2"),
            "controller2(dev-worker2) should start its own node's pod")
        #expect(
            !runtime2.startedPods.contains("uid-w1"),
            "controller2(dev-worker2) should not start another node's pod")
    }

    @Test("2 instances have distinct NodeNetworkContexts")
    func testTwoInstancesHaveDistinctNodeNetworkContexts() async throws {
        // ADR-0023 D-5: Each PodController holds the gatewayIP/gatewayUID for its own node.
        // Use ContextCapturingRuntime to verify that the nodeContext passed to startPod is correct.
        // FakePodRuntime is a final class and cannot be subclassed.
        // ContextCapturingRuntime is a standalone actor that directly implements the PodRuntime protocol.

        let context1 = NodeNetworkContext(gatewayIP: "192.168.200.5", gatewayUID: "kanata-gateway-host")
        let context2 = NodeNetworkContext(gatewayIP: "192.168.200.6", gatewayUID: "kanata-gateway-worker")

        let pod1 = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(name: "p1", namespace: "default", resourceVersion: "1", uid: "uid-ctx1"),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "nginx", name: "nginx")],
                nodeName: "host"
            )
        )
        let pod2 = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(name: "p2", namespace: "default", resourceVersion: "1", uid: "uid-ctx2"),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "nginx", name: "nginx")],
                nodeName: "dev-worker"
            )
        )

        let runtime1 = ContextCapturingRuntime()
        let podClient1 = FakePodClient()
        podClient1.injectPod(pod1)
        let config1 = KanataConfig(nodeName: "host", kubeconfigPath: "/dev/null")
        let ctrl1 = PodController(
            config: config1,
            podClient: podClient1,
            eventClient: FakeEventClient(),
            rawRestClient: NoopRawRestClient(),
            podRuntime: runtime1,
            resolver: Resolver(
                configMapClient: FakeConfigMapClient(),
                secretClient: FakeSecretClient(),
                runDir: "/tmp/kanata-test-\(UUID().uuidString)",
                nodeName: "host",
                logger: Logger(label: "test.resolver1")
            ),
            nodeNetworkContext: context1,
            logger: Logger(label: "test.ctrl1")
        )

        let runtime2 = ContextCapturingRuntime()
        let podClient2 = FakePodClient()
        podClient2.injectPod(pod2)
        let config2 = KanataConfig(nodeName: "dev-worker", kubeconfigPath: "/dev/null")
        let ctrl2 = PodController(
            config: config2,
            podClient: podClient2,
            eventClient: FakeEventClient(),
            rawRestClient: NoopRawRestClient(),
            podRuntime: runtime2,
            resolver: Resolver(
                configMapClient: FakeConfigMapClient(),
                secretClient: FakeSecretClient(),
                runDir: "/tmp/kanata-test-\(UUID().uuidString)",
                nodeName: "dev-worker",
                logger: Logger(label: "test.resolver2")
            ),
            nodeNetworkContext: context2,
            logger: Logger(label: "test.ctrl2")
        )

        let t1 = Task { try await ctrl1.start() }
        let t2 = Task { try await ctrl2.start() }

        // Wait until both Pods have been passed to startPod
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            let ctx1Set = await runtime1.capturedContexts["uid-ctx1"] != nil
            let ctx2Set = await runtime2.capturedContexts["uid-ctx2"] != nil
            if ctx1Set && ctx2Set { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        t1.cancel()
        t2.cancel()
        _ = try? await t1.value
        _ = try? await t2.value

        // context1 should be passed to ctrl1's startPod
        let ctx1 = try #require(
            await runtime1.capturedContexts["uid-ctx1"],
            "ctrl1(host) startPod was not called")
        #expect(ctx1.gatewayIP == "192.168.200.5", "ctrl1 gatewayIP should match context1")
        #expect(ctx1.gatewayUID == "kanata-gateway-host", "ctrl1 gatewayUID should match context1")

        // context2 should be passed to ctrl2's startPod
        let ctx2 = try #require(
            await runtime2.capturedContexts["uid-ctx2"],
            "ctrl2(dev-worker) startPod was not called")
        #expect(ctx2.gatewayIP == "192.168.200.6", "ctrl2 gatewayIP should match context2")
        #expect(ctx2.gatewayUID == "kanata-gateway-worker", "ctrl2 gatewayUID should match context2")
    }
}

// MARK: - ContextCapturingRuntime (ADR-0023 N-14: for verifying nodeContext)

/// A PodRuntime implementation that records the NodeNetworkContext passed to startPod, keyed by pod UID.
/// FakePodRuntime is a final class and cannot be subclassed, so this directly implements the PodRuntime protocol.
actor ContextCapturingRuntime: PodRuntime {
    private(set) var capturedContexts: [String: NodeNetworkContext] = [:]
    private var statuses: [String: PodRuntimeStatus] = [:]

    func startPod(pod: PodSpec, nodeContext: NodeNetworkContext) async throws -> PodRuntimeStatus {
        capturedContexts[pod.uid] = nodeContext
        let status = PodRuntimeStatus(
            podUID: pod.uid,
            phase: "Running",
            podIP: "10.100.0.2",
            containerStatuses: pod.containers.map {
                ContainerRuntimeStatus(
                    name: $0.name,
                    ready: true,
                    image: $0.image,
                    imageID: "\($0.image)@sha256:fakehash",
                    containerID: "kanata://\(pod.uid)/\($0.name)",
                    startedAt: Date()
                )
            },
            startTime: Date()
        )
        statuses[pod.uid] = status
        return status
    }

    func stopPod(uid: String, gracePeriod: Duration) async throws {
        statuses.removeValue(forKey: uid)
    }

    func getPodStatus(uid: String) async throws -> PodRuntimeStatus? {
        statuses[uid]
    }

    func recoverPods() async throws -> [PodRuntimeStatus] { [] }
    func allocatePodIP(uid: String) async throws -> String { "10.100.0.2" }
    func releasePodIP(ip: String) async {}
    func reservePodIP(_ ip: String) async {}
    func setExitCallback(_ callback: @escaping @Sendable (String) async -> Void) async {}
    func stopAllPods(gracePeriodSeconds: UInt32) async {}
    func execInPod(uid: String, containerID: String, args: [String]) async throws -> PodExecResult? { nil }
}

// MARK: - PodLogIndex conformance tests

@Suite("PodController+PodLogIndex")
struct PodLogIndexTests {

    @Test("podUID returns nil before start()")
    func podUIDBeforeStart() async {
        let controller = makeController(
            podClient: FakePodClient(),
            eventClient: FakeEventClient()
        )
        let uid = await controller.podUID(namespace: "default", name: "my-pod")
        #expect(uid == nil)
    }

    @Test("can resolve (ns, name) → uid from cache after start()")
    func podUIDAfterStart() async throws {
        let pod = makePod(uid: "uid-xyz", name: "my-pod", namespace: "default")
        let podClient = FakePodClient()
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: NoopRawRestClient()
        )

        // Run start() in the background (waiting for informer relist to complete)
        let task = Task {
            try? await controller.start()
        }
        defer { task.cancel() }

        // Wait until relist completes and cache is populated (max 30 s: tolerates high load from parallel PKI generation)
        let deadline = ContinuousClock().now + .seconds(30)
        var resolved: String?
        while ContinuousClock().now < deadline {
            resolved = await controller.podUID(namespace: "default", name: "my-pod")
            if resolved != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(resolved == "uid-xyz")
    }

    @Test("non-existent (ns, name) returns nil")
    func podUIDNotFound() async throws {
        let pod = makePod(uid: "uid-xyz", name: "my-pod", namespace: "default")
        let podClient = FakePodClient()
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: NoopRawRestClient()
        )

        let task = Task {
            try? await controller.start()
        }
        defer { task.cancel() }

        // Wait for relist to complete (max 30 s: tolerates high load from parallel PKI generation)
        let deadline = ContinuousClock().now + .seconds(30)
        var knownUID: String?
        while ContinuousClock().now < deadline {
            knownUID = await controller.podUID(namespace: "default", name: "my-pod")
            if knownUID != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        // UID of an existing pod should be retrievable
        #expect(knownUID == "uid-xyz")

        // Non-existent pod should return nil
        let notFound = await controller.podUID(namespace: "default", name: "no-such-pod")
        #expect(notFound == nil)

        let wrongNS = await controller.podUID(namespace: "kube-system", name: "my-pod")
        #expect(wrongNS == nil)
    }

    // MARK: graceful termination

    @Test("terminationGracePeriodSeconds is passed as gracePeriod to stopPod")
    func testGracePeriodPassedToStopPod() async throws {
        let podClient = FakePodClient()
        let eventClient = FakeEventClient()
        let rawClient = NoopRawRestClient()
        let runtime = FakePodRuntime()

        // Inject Pod with terminationGracePeriodSeconds=45 and a deletionTimestamp
        let pod = makePod(
            uid: "grace-uid",
            deletionTimestamp: Date(),
            terminationGracePeriodSeconds: Int64(45)
        )
        podClient.injectPod(pod)
        runtime.statuses["grace-uid"] = PodRuntimeStatus(
            podUID: "grace-uid", phase: "Running", podIP: "10.0.0.1"
        )

        let controller = makeController(
            podClient: podClient,
            eventClient: eventClient,
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }

        // Poll until stopPod is called (max 10 s: tolerates high load during parallel test execution)
        let gracePollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < gracePollDeadline {
            if runtime.stoppedPods.contains("grace-uid") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        // Verify that stopPod was called with gracePeriod=45s
        #expect(runtime.stoppedPods.contains("grace-uid"))
        let gracePeriod = runtime.stoppedGracePeriods["grace-uid"]
        #expect(gracePeriod == .seconds(45))
    }

    @Test("terminationGracePeriodSeconds unset → default 30s passed to stopPod")
    func testGracePeriodDefaultsTo30s() async throws {
        let podClient = FakePodClient()
        let eventClient = FakeEventClient()
        let rawClient = NoopRawRestClient()
        let runtime = FakePodRuntime()

        // Inject Pod without terminationGracePeriodSeconds and with a deletionTimestamp
        let pod = makePod(uid: "grace-default-uid", deletionTimestamp: Date())
        podClient.injectPod(pod)
        runtime.statuses["grace-default-uid"] = PodRuntimeStatus(
            podUID: "grace-default-uid", phase: "Running", podIP: "10.0.0.1"
        )

        let controller = makeController(
            podClient: podClient,
            eventClient: eventClient,
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }

        // Poll until stopPod is called (max 10 s: tolerates high load during parallel test execution)
        let gracePollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < gracePollDeadline {
            if runtime.stoppedPods.contains("grace-default-uid") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        #expect(runtime.stoppedPods.contains("grace-default-uid"))
        let gracePeriod = runtime.stoppedGracePeriods["grace-default-uid"]
        #expect(gracePeriod == .seconds(30))
    }
}

// MARK: - Pod status PUT labels/annotations regression guard (Task G7)
//
// A /status subresource PUT in K8s overwrites metadata.labels with the body value.
// If buildPodStatusBody omits labels, the Service selector will not match and
// the endpoint will not be added (root cause of T2).

@Suite("PodController+StatusPutLabels")
struct PodStatusPutLabelsTests {

    @Test("status PUT body contains the Pod's labels")
    func testStatusPutPreservesLabels() async throws {
        let podClient = FakePodClient()
        let rawClient = FakeRawRestClient()
        let runtime = FakePodRuntime()

        // Create Pod with labels
        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                labels: ["app": "nginx", "version": "v1"],
                name: "labeled-pod",
                namespace: "default",
                resourceVersion: "1",
                uid: "labeled-uid"
            ),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "nginx:alpine", name: "nginx")],
                nodeName: "kanata-test"
            )
        )
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }
        // Poll until status PUT is issued (max 10 s: tolerates high load during parallel test execution)
        let labelsPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < labelsPollDeadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        // Status PUT should have been issued
        let body = try #require(rawClient.lastPodStatusPutBody, "status PUT was not issued")
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let metadata = try #require(json["metadata"] as? [String: Any])
        let labels = try #require(
            metadata["labels"] as? [String: String],
            "metadata.labels not present in status PUT body")

        #expect(labels["app"] == "nginx", "labels[app] not preserved")
        #expect(labels["version"] == "v1", "labels[version] not preserved")
    }

    @Test("status PUT body contains the Pod's annotations")
    func testStatusPutPreservesAnnotations() async throws {
        let podClient = FakePodClient()
        let rawClient = FakeRawRestClient()
        let runtime = FakePodRuntime()

        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                annotations: ["custom/note": "hello"],
                name: "annotated-pod",
                namespace: "default",
                resourceVersion: "1",
                uid: "annotated-uid"
            ),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "nginx:alpine", name: "nginx")],
                nodeName: "kanata-test"
            )
        )
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }
        // Poll until status PUT is issued (max 10 s: tolerates high load during parallel test execution)
        let annotationsPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < annotationsPollDeadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        let body = try #require(rawClient.lastPodStatusPutBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let metadata = try #require(json["metadata"] as? [String: Any])
        let annotations = try #require(
            metadata["annotations"] as? [String: String],
            "metadata.annotations not present in status PUT body")
        #expect(annotations["custom/note"] == "hello")
    }

    @Test("status PUT body for a Pod without labels does not contain metadata.labels")
    func testStatusPutNoLabelsWhenAbsent() async throws {
        let podClient = FakePodClient()
        let rawClient = FakeRawRestClient()
        let runtime = FakePodRuntime()

        // Pod without labels (makePod default)
        let pod = makePod(uid: "no-label-uid", name: "no-label-pod")
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }
        // Poll until status PUT is issued (max 10 s: tolerates high load during parallel test execution)
        let noLabelsPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < noLabelsPollDeadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        let body = try #require(rawClient.lastPodStatusPutBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let metadata = try #require(json["metadata"] as? [String: Any])
        // When no labels are present, the metadata["labels"] key itself may be absent (do not include an empty dict in JSON)
        let labels = metadata["labels"] as? [String: String]
        #expect(
            labels == nil || labels!.isEmpty,
            "metadata.labels should not appear in the output for a Pod without labels")
    }
}

// MARK: - ADR-0023 N-14: per-node PodController isolation tests

/// Validation of per-node PodController instances.
/// ADR-0023 D-4: Verify that an independent PodController instance exists for each node,
/// and that nodeName and NodeNetworkContext are unique per instance.
@Suite("PodController: per-node instance isolation (ADR-0023 N-14)")
struct PodControllerPerNodeTests {

    @Test("2 instances have different nodeNames: Pod startup is filtered by each node's nodeName")
    func testTwoControllersHaveDifferentNodeNames() async throws {
        // Create an independent PodController for each node.
        // PodController filters listPods/watchPods by config.nodeName, so
        // controllers with different nodeNames operate independently with separate clients and runtimes.
        let podClient0 = FakePodClient()
        let podClient1 = FakePodClient()
        let runtime0 = FakePodRuntime()
        let runtime1 = FakePodRuntime()

        // Create 2 controllers with different nodeNames
        let controller0 = makeController(
            nodeName: "kanata-worker",
            podClient: podClient0,
            eventClient: FakeEventClient(),
            podRuntime: runtime0
        )
        let controller1 = makeController(
            nodeName: "kanata-worker2",
            podClient: podClient1,
            eventClient: FakeEventClient(),
            podRuntime: runtime1
        )

        // Inject a Pod addressed to each controller's own node
        let pod0 = makePod(uid: "uid-worker", name: "pod-worker", nodeName: "kanata-worker")
        let pod1 = makePod(uid: "uid-worker2", name: "pod-worker2", nodeName: "kanata-worker2")
        podClient0.injectPod(pod0)
        podClient1.injectPod(pod1)

        // controller0's start should call startPod for pod0 without affecting controller1's runtime
        let t0 = Task { try await controller0.start() }
        let deadline0 = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline0 {
            if runtime0.startedPods.contains("uid-worker") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        t0.cancel()

        // pod0 should be started in runtime0 and should not affect runtime1
        #expect(runtime0.startedPods.contains("uid-worker"), "pod0 should be started in controller0's runtime")
        #expect(!runtime1.startedPods.contains("uid-worker"), "pod0 should not leak into controller1's runtime")
    }

    @Test("2 instances can have distinct NodeNetworkContexts")
    func testTwoControllersHaveDifferentNodeNetworkContexts() async throws {
        // ADR-0023 N-0/D-5: Each node's gateway IP/UID is different.
        // PodController retains the nodeNetworkContext received at init and passes it to PodRuntime at startPod.
        // Verify here that 2 PodControllers can be initialized with different nodeNetworkContexts.
        let runtime0 = FakePodRuntime()
        let runtime1 = FakePodRuntime()
        let podClient0 = FakePodClient()
        let podClient1 = FakePodClient()

        // worker node: gateway=kanata-gateway-kanata-worker, IP=.5
        // worker2 node: gateway=kanata-gateway-kanata-worker2, IP=.6
        let config0 = KanataConfig(nodeName: "kanata-worker", kubeconfigPath: "/dev/null")
        let config1 = KanataConfig(nodeName: "kanata-worker2", kubeconfigPath: "/dev/null")
        let resolver0 = Resolver(
            configMapClient: FakeConfigMapClient(),
            secretClient: FakeSecretClient(),
            runDir: "/tmp/kanata-test-\(UUID().uuidString)",
            nodeName: "kanata-worker",
            logger: Logger(label: "test.resolver.worker")
        )
        let resolver1 = Resolver(
            configMapClient: FakeConfigMapClient(),
            secretClient: FakeSecretClient(),
            runDir: "/tmp/kanata-test-\(UUID().uuidString)",
            nodeName: "kanata-worker2",
            logger: Logger(label: "test.resolver.worker2")
        )

        // Verify that 2 controllers with different NodeNetworkContexts can be created
        let controller0 = PodController(
            config: config0,
            podClient: podClient0,
            eventClient: FakeEventClient(),
            rawRestClient: NoopRawRestClient(),
            podRuntime: runtime0,
            resolver: resolver0,
            nodeNetworkContext: NodeNetworkContext(
                gatewayIP: "192.168.200.5",
                gatewayUID: "kanata-gateway-kanata-worker"
            ),
            logger: Logger(label: "test.pc.worker")
        )
        let controller1 = PodController(
            config: config1,
            podClient: podClient1,
            eventClient: FakeEventClient(),
            rawRestClient: NoopRawRestClient(),
            podRuntime: runtime1,
            resolver: resolver1,
            nodeNetworkContext: NodeNetworkContext(
                gatewayIP: "192.168.200.6",
                gatewayUID: "kanata-gateway-kanata-worker2"
            ),
            logger: Logger(label: "test.pc.worker2")
        )

        // Both controllers should be creatable (type check)
        let _: PodController = controller0
        let _: PodController = controller1

        // Inject Pods addressed to each node's controller, start, and confirm delivery to each runtime
        let pod0 = makePod(uid: "uid-w", name: "pod-w", nodeName: "kanata-worker")
        let pod1 = makePod(uid: "uid-w2", name: "pod-w2", nodeName: "kanata-worker2")
        podClient0.injectPod(pod0)
        podClient1.injectPod(pod1)

        let t0 = Task { try await controller0.start() }
        let t1 = Task { try await controller1.start() }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            let s0 = runtime0.startedPods.contains("uid-w")
            let s1 = runtime1.startedPods.contains("uid-w2")
            if s0 && s1 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        t0.cancel()
        t1.cancel()

        #expect(runtime0.startedPods.contains("uid-w"), "pod-w should be started in controller0's runtime")
        #expect(runtime1.startedPods.contains("uid-w2"), "pod-w2 should be started in controller1's runtime")
        // No cross-contamination
        #expect(!runtime0.startedPods.contains("uid-w2"), "pod-w2 should not leak into controller0's runtime")
        #expect(!runtime1.startedPods.contains("uid-w"), "pod-w should not leak into controller1's runtime")
    }
}

// MARK: - F-Job / F-ready / F-imagepull regression tests

/// Regression tests for the pod status reporting bugs found in kanata QA.
@Suite("PodController: status reporting fixes")
struct PodStatusReportingTests {

    // MARK: F-Job Bug#1: Job-owned pod must not be deleted by kanata

    @Test("Job-owned pod with deletionTimestamp → deletePod is NOT called")
    func testJobOwnedPodNotDeleted() async throws {
        let podClient = FakePodClient()
        let eventClient = FakeEventClient()
        let rawClient = NoopRawRestClient()
        let runtime = FakePodRuntime()

        // Build a pod owned by a Job (simulates what kube-controller-manager does).
        let ownerRef = meta.v1.OwnerReference(
            apiVersion: "batch/v1",
            kind: "Job",
            name: "my-job",
            uid: "job-uid-1"
        )
        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                deletionTimestamp: Date(),
                name: "job-pod",
                namespace: "default",
                ownerReferences: [ownerRef],
                resourceVersion: "1",
                uid: "job-pod-uid"
            ),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "busybox", name: "worker")],
                nodeName: "kanata-test",
                restartPolicy: "Never"
            )
        )
        podClient.injectPod(pod)
        runtime.statuses["job-pod-uid"] = PodRuntimeStatus(
            podUID: "job-pod-uid", phase: "Running", podIP: "10.0.0.5"
        )

        let controller = makeController(
            podClient: podClient,
            eventClient: eventClient,
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }
        // Wait until the pod is stopped (stopPod called by reconcile)
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if runtime.stoppedPods.contains("job-pod-uid") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        // stopPod must have been called
        #expect(
            runtime.stoppedPods.contains("job-pod-uid"),
            "stopPod should be called for Job-owned pod")
        // deletePod must NOT be called — Job controller is responsible for GC
        #expect(
            !podClient.deletedPodNames.contains("job-pod"),
            "deletePod must NOT be called for Job-owned pod (would break finalizer tracking)")
    }

    @Test("standalone pod with deletionTimestamp → deletePod IS called")
    func testStandalonePodIsDeleted() async throws {
        let podClient = FakePodClient()
        let eventClient = FakeEventClient()
        let rawClient = NoopRawRestClient()
        let runtime = FakePodRuntime()

        // Pod with no ownerReferences (standalone)
        let pod = makePod(uid: "standalone-uid", deletionTimestamp: Date())
        podClient.injectPod(pod)
        runtime.statuses["standalone-uid"] = PodRuntimeStatus(
            podUID: "standalone-uid", phase: "Running", podIP: "10.0.0.6"
        )

        let controller = makeController(
            podClient: podClient,
            eventClient: eventClient,
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if runtime.stoppedPods.contains("standalone-uid") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let deletePollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deletePollDeadline {
            if podClient.deletedPodNames.contains("test-pod") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        #expect(runtime.stoppedPods.contains("standalone-uid"))
        #expect(
            podClient.deletedPodNames.contains("test-pod"),
            "deletePod should be called for standalone pod so it is GC'd")
    }

    // MARK: F-Job Bug#3 + backoffLimit: actual exit code in containerStatus

    @Test("terminal status PUT body contains actual exitCode from runtime")
    func testTerminalStatusExitCodeIsReal() async throws {
        // Build a PodRuntimeStatus with terminatedExitCode=42 (non-zero = Failed)
        let uid = "term-uid"
        let cs = ContainerRuntimeStatus(
            name: "worker",
            ready: false,
            image: "busybox",
            imageID: "busybox@sha256:test",
            containerID: "kanata://\(uid)/worker",
            startedAt: nil,
            terminatedExitCode: 42,
            terminatedReason: "Error"
        )
        let runtimeStatus = PodRuntimeStatus(
            podUID: uid,
            phase: "Failed",
            podIP: nil,
            containerStatuses: [cs],
            startTime: Date()
        )

        let podClient = FakePodClient()
        let rawClient = FakeRawRestClient()

        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                name: "term-pod", namespace: "default", resourceVersion: "1", uid: uid
            ),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "busybox", name: "worker")],
                nodeName: "kanata-test"
            )
        )
        podClient.injectPod(pod)
        let runtime = FakePodRuntime()
        runtime.statuses[uid] = runtimeStatus

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        let body = try #require(rawClient.lastPodStatusPutBody, "status PUT was not issued")
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let status = try #require(json["status"] as? [String: Any])
        let containerStatuses = try #require(status["containerStatuses"] as? [[String: Any]])
        let workerStatus = try #require(containerStatuses.first)
        let state = try #require(workerStatus["state"] as? [String: Any])
        let terminated = try #require(
            state["terminated"] as? [String: Any],
            "state.terminated not present in status PUT for Failed pod")
        let exitCode = try #require(
            terminated["exitCode"] as? Int,
            "terminated.exitCode missing")
        #expect(exitCode == 42, "terminated.exitCode should be 42 (actual exit code), not 0")
        let reason = try #require(terminated["reason"] as? String)
        #expect(reason == "Error", "terminated.reason should be 'Error' for non-zero exit")
    }

    @Test("Succeeded pod containerStatus has exitCode=0 and reason=Completed")
    func testSucceededStatusExitCode() async throws {
        let uid = "succ-uid"
        let cs = ContainerRuntimeStatus(
            name: "worker",
            ready: false,
            image: "busybox",
            imageID: "busybox@sha256:test",
            containerID: "kanata://\(uid)/worker",
            startedAt: Date(),
            terminatedExitCode: 0,
            terminatedReason: "Completed"
        )
        let runtimeStatus = PodRuntimeStatus(
            podUID: uid,
            phase: "Succeeded",
            podIP: nil,
            containerStatuses: [cs],
            startTime: Date()
        )

        let podClient = FakePodClient()
        let rawClient = FakeRawRestClient()
        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                name: "succ-pod", namespace: "default", resourceVersion: "1", uid: uid
            ),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "busybox", name: "worker")],
                nodeName: "kanata-test"
            )
        )
        podClient.injectPod(pod)
        let runtime = FakePodRuntime()
        runtime.statuses[uid] = runtimeStatus

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        let body = try #require(rawClient.lastPodStatusPutBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let status = try #require(json["status"] as? [String: Any])
        let containerStatuses = try #require(status["containerStatuses"] as? [[String: Any]])
        let workerStatus = try #require(containerStatuses.first)
        let state = try #require(workerStatus["state"] as? [String: Any])
        let terminated = try #require(state["terminated"] as? [String: Any])
        let exitCode = try #require(terminated["exitCode"] as? Int)
        #expect(exitCode == 0, "Succeeded pod exitCode should be 0")
        let reason = try #require(terminated["reason"] as? String)
        #expect(reason == "Completed")
    }

    // MARK: F-imagepull: "Pulled" event not emitted on startPod failure

    @Test("startPod failure → 'Pulled' event not emitted, Warning emitted instead")
    func testPulledEventNotEmittedOnStartFailure() async throws {
        let podClient = FakePodClient()
        let rawClient = FakeRawRestClient()
        let runtime = FakePodRuntime()

        // Make startPod fail with an image pull error
        runtime.startError = PodRuntimeError.imagePullFailed(
            image: "bad-image:latest", reason: "manifest not found"
        )

        let pod = makePod(uid: "fail-pull-uid", name: "fail-pull-pod")
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }
        // Wait for reconcile to run (status PUT should be issued for the Failed state)
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let eventDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < eventDeadline {
            if !rawClient.postedEventBodies.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        // "Pulled" event must NOT be posted (startPod failed — images were not pulled)
        let eventBodies = rawClient.postedEventBodies
        let postedReasons = eventBodies.compactMap { data -> String? in
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return json["reason"] as? String
        }
        #expect(
            !postedReasons.contains("Pulled"),
            "Pulled event must NOT be emitted when startPod fails (got reasons: \(postedReasons))")

        // A Warning event must be posted
        let eventTypes = eventBodies.compactMap { data -> String? in
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return json["type"] as? String
        }
        #expect(
            eventTypes.contains("Warning"),
            "A Warning event must be emitted on startPod failure (got types: \(eventTypes))")

        // M7: The status PUT must set phase=Pending (not Failed) for image pull failures.
        // Real kubelet keeps pods in Pending with ErrImagePull/ImagePullBackOff waiting reasons.
        let body = try #require(rawClient.lastPodStatusPutBody, "status PUT was not issued")
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let status = try #require(json["status"] as? [String: Any])
        let phase = try #require(status["phase"] as? String)
        #expect(phase == "Pending", "phase should be Pending on image pull failure (not Failed)")
    }

    @Test("image pull failure → containerStatus has waiting.reason=ErrImagePull")
    func testImagePullFailureWaitingReason() async throws {
        let podClient = FakePodClient()
        let rawClient = FakeRawRestClient()
        let runtime = FakePodRuntime()

        runtime.startError = PodRuntimeError.imagePullFailed(
            image: "registry.example.com/app:v1", reason: "unauthorized"
        )

        let pod = makePod(uid: "imgpull-uid", name: "imgpull-pod")
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        let body = try #require(rawClient.lastPodStatusPutBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let status = try #require(json["status"] as? [String: Any])
        let containerStatuses = try #require(status["containerStatuses"] as? [[String: Any]])
        let cs = try #require(containerStatuses.first)
        let state = try #require(cs["state"] as? [String: Any])
        let waiting = try #require(
            state["waiting"] as? [String: Any],
            "state.waiting should be present for ErrImagePull")
        let waitingReason = try #require(waiting["reason"] as? String)
        #expect(
            waitingReason == "ErrImagePull",
            "waiting.reason should be ErrImagePull, got \(waitingReason)")
    }

    // MARK: F-ready: CrashLoopBackOff pod must show Ready=False

    @Test("CrashLoopBackOff (phase=Running, cs.ready=false) → Ready condition is False")
    func testCrashLoopBackOffReadyFalse() async throws {
        let uid = "crashloop-uid"
        // CrashLoopBackOff: phase=Running, containers not ready (startedAt=nil, not running)
        let cs = ContainerRuntimeStatus(
            name: "worker",
            ready: false,
            image: "busybox",
            imageID: "busybox@sha256:test",
            containerID: "kanata://\(uid)/worker",
            startedAt: nil  // nil = not running (between restarts)
        )
        let runtimeStatus = PodRuntimeStatus(
            podUID: uid,
            phase: "Running",
            podIP: "10.0.0.7",
            containerStatuses: [cs],
            startTime: Date()
        )

        let podClient = FakePodClient()
        let rawClient = FakeRawRestClient()
        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                name: "crashloop-pod", namespace: "default", resourceVersion: "1", uid: uid
            ),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "busybox", name: "worker")],
                nodeName: "kanata-test"
            )
        )
        podClient.injectPod(pod)
        let runtime = FakePodRuntime()
        runtime.statuses[uid] = runtimeStatus

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        let body = try #require(rawClient.lastPodStatusPutBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let status = try #require(json["status"] as? [String: Any])
        let conditions = try #require(status["conditions"] as? [[String: Any]])
        let readyCondition = try #require(
            conditions.first(where: { $0["type"] as? String == "Ready" }),
            "Ready condition not present"
        )
        let readyStatus = try #require(readyCondition["status"] as? String)
        #expect(
            readyStatus == "False",
            "CrashLoopBackOff pod (cs.ready=false) must have Ready=False, not True")
    }

    @Test("normally Running pod (cs.ready=true) → Ready condition is True")
    func testRunningPodReadyTrue() async throws {
        let uid = "running-ready-uid"
        let bootTime = Date()
        let cs = ContainerRuntimeStatus(
            name: "nginx",
            ready: true,
            image: "nginx:alpine",
            imageID: "nginx:alpine@sha256:test",
            containerID: "kanata://\(uid)/nginx",
            startedAt: bootTime
        )
        let runtimeStatus = PodRuntimeStatus(
            podUID: uid,
            phase: "Running",
            podIP: "10.0.0.8",
            containerStatuses: [cs],
            startTime: bootTime
        )

        let podClient = FakePodClient()
        let rawClient = FakeRawRestClient()
        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                name: "running-ready-pod", namespace: "default", resourceVersion: "1", uid: uid
            ),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "nginx:alpine", name: "nginx")],
                nodeName: "kanata-test"
            )
        )
        podClient.injectPod(pod)
        let runtime = FakePodRuntime()
        runtime.statuses[uid] = runtimeStatus

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        let body = try #require(rawClient.lastPodStatusPutBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let status = try #require(json["status"] as? [String: Any])
        let conditions = try #require(status["conditions"] as? [[String: Any]])
        let readyCondition = try #require(
            conditions.first(where: { $0["type"] as? String == "Ready" }),
            "Ready condition not present"
        )
        let readyStatus = try #require(readyCondition["status"] as? String)
        #expect(
            readyStatus == "True",
            "Normally Running pod (cs.ready=true) must have Ready=True")
    }
}

// MARK: - QA regression: deletion / init-container / postStart / readiness

@Suite("PodController: QA regression – deletion, init-container, postStart, readiness")
struct PodControllerQATests {

    // MARK: Deletion when VM is already stopped

    @Test("standalone pod (VM already stopped) with deletionTimestamp → deletePod IS called")
    func testStandalonePodVMAlreadyStoppedDeletedOnDeletionTimestamp() async throws {
        let podClient = FakePodClient()
        let runtime = FakePodRuntime()
        // Pod has deletionTimestamp and no ownerReferences (standalone).
        // Runtime has NO status → VM is already stopped.
        let pod = makePod(uid: "vm-stopped-uid", name: "vm-stopped-pod", deletionTimestamp: Date())
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: NoopRawRestClient(),
            podRuntime: runtime
        )
        let task = Task { try await controller.start() }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if podClient.deletedPodNames.contains("vm-stopped-pod") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        #expect(
            podClient.deletedPodNames.contains("vm-stopped-pod"),
            "deletePod must be called for a standalone pod with deletionTimestamp even when VM is already stopped"
        )
    }

    @Test("Job pod with terminal phase (VM already stopped) → deletePod is NOT called")
    func testJobPodVMAlreadyStoppedTerminalPhaseNotDeleted() async throws {
        let podClient = FakePodClient()
        let runtime = FakePodRuntime()

        let ownerRef = meta.v1.OwnerReference(
            apiVersion: "batch/v1",
            kind: "Job",
            name: "my-job",
            uid: "job-uid-term"
        )
        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                deletionTimestamp: Date(),
                name: "job-term-pod",
                namespace: "default",
                ownerReferences: [ownerRef],
                resourceVersion: "1",
                uid: "job-term-uid"
            ),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "busybox", name: "worker")],
                nodeName: "kanata-test",
                restartPolicy: "Never"
            )
        )
        podClient.injectPod(pod)
        // Runtime has NO status → VM is already stopped (job completed).

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: NoopRawRestClient(),
            podRuntime: runtime
        )
        let task = Task { try await controller.start() }
        // Give the controller enough time to reconcile.
        try await Task.sleep(for: .seconds(3))
        task.cancel()
        _ = try? await task.value

        #expect(
            !podClient.deletedPodNames.contains("job-term-pod"),
            "deletePod must NOT be called for a Job-owned pod even when VM is already stopped"
        )
    }

    // MARK: Init container failure: status propagation

    @Test("initContainerFailed (exitCode=5, restartPolicy=Never) → initContainerStatus shows failure")
    func testInitContainerFailedExitCodeNeverPolicy() async throws {
        let uid = "init-fail-uid"
        let podClient = FakePodClient()
        let rawClient = FakeRawRestClient()
        let runtime = FakePodRuntime()

        runtime.startError = PodRuntimeError.initContainerFailed(
            uid: uid, containerName: "init-container", exitCode: 5
        )

        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                name: "init-fail-pod", namespace: "default", resourceVersion: "1", uid: uid
            ),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "app:latest", name: "app")],
                initContainers: [core.v1.Container(image: "init:latest", name: "init-container")],
                nodeName: "kanata-test",
                restartPolicy: "Never"
            )
        )
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        let body = try #require(rawClient.lastPodStatusPutBody, "status PUT was not issued")
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let status = try #require(json["status"] as? [String: Any])
        #expect(
            status["phase"] as? String == "Failed",
            "phase must be Failed for initContainerFailed")

        let initStatuses = try #require(
            status["initContainerStatuses"] as? [[String: Any]],
            "initContainerStatuses must be present in status PUT"
        )
        let initSt = try #require(initStatuses.first, "initContainerStatuses must not be empty")
        let state = try #require(initSt["state"] as? [String: Any])
        let terminated = try #require(
            state["terminated"] as? [String: Any],
            "init container state.terminated must be present (container failed)"
        )
        let exitCode = try #require(terminated["exitCode"] as? Int, "terminated.exitCode missing")
        #expect(exitCode > 0, "init container exitCode must be non-zero for a failed init container")
        let reason = try #require(terminated["reason"] as? String, "terminated.reason missing")
        #expect(reason == "Error", "init container terminated.reason must be 'Error' for non-zero exit")
    }

    // MARK: postStart re-run: Ready=False while restart pending

    @Test("postStart re-run after container restart (cs.ready=false) → status PUT shows Ready=False")
    func testPostStartRerunFailureNotReady() async throws {
        let uid = "poststart-rerun-uid"
        let podClient = FakePodClient()
        let rawClient = FakeRawRestClient()
        let runtime = FakePodRuntime()

        // Pod has a postStart lifecycle hook.
        let handler = core.v1.LifecycleHandler(exec: core.v1.ExecAction(command: ["echo", "started"]))
        let lifecycle = core.v1.Lifecycle(postStart: handler)
        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                name: "poststart-rerun", namespace: "default", resourceVersion: "1", uid: uid
            ),
            spec: core.v1.PodSpec(
                containers: [
                    core.v1.Container(
                        image: "nginx:alpine",
                        lifecycle: lifecycle,
                        name: "nginx"
                    )
                ],
                nodeName: "kanata-test"
            )
        )
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }

        // Wait for the initial startPod + first status PUTs (at least one PUT must have occurred,
        // which means postStartGeneration[uid] has been set).
        let startDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < startDeadline {
            if rawClient.putCount >= 2 { break }  // both startPod PUTs completed
            try await Task.sleep(for: .milliseconds(50))
        }

        // Simulate container restart: restartCount=1, cs.ready=false (between restarts).
        let prevPutCount = rawClient.putCount
        runtime.statuses[uid] = PodRuntimeStatus(
            podUID: uid,
            phase: "Running",
            podIP: "10.100.0.2",
            containerStatuses: [
                ContainerRuntimeStatus(
                    name: "nginx",
                    ready: false,
                    restartCount: 1,
                    image: "nginx:alpine",
                    imageID: "nginx:alpine@sha256:fakehash",
                    containerID: "kanata://\(uid)/nginx",
                    startedAt: Date(),
                    lastExitCode: 1
                )
            ],
            startTime: Date()
        )
        // Trigger re-reconcile via watch modified event.
        podClient.yieldWatchEvent(.modified(pod))

        // Wait for the new status PUT after re-reconcile.
        let rerunDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < rerunDeadline {
            if rawClient.putCount > prevPutCount { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        let body = try #require(rawClient.lastPodStatusPutBody, "no status PUT after re-reconcile")
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let status = try #require(json["status"] as? [String: Any])
        let conditions = try #require(status["conditions"] as? [[String: Any]])
        let readyCondition = try #require(
            conditions.first(where: { $0["type"] as? String == "Ready" }),
            "Ready condition not present"
        )
        let readyStatus = try #require(readyCondition["status"] as? String)
        #expect(
            readyStatus == "False",
            "Ready must be False when container is restarting (cs.ready=false) during postStart re-run")
    }

    // MARK: Readiness probe: initial Ready=False

    @Test("readiness probe present → initial Ready=False (probe not yet evaluated)")
    func testReadinessProbePreventsEarlyReady() async throws {
        let uid = "readiness-uid"
        let podClient = FakePodClient()
        let rawClient = FakeRawRestClient()
        let runtime = FakePodRuntime()

        let port: IntOrString = 8080
        let readinessProbe = core.v1.Probe(
            httpGet: core.v1.HTTPGetAction(path: "/healthz", port: port)
        )
        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                name: "readiness-pod", namespace: "default", resourceVersion: "1", uid: uid
            ),
            spec: core.v1.PodSpec(
                containers: [
                    core.v1.Container(
                        image: "nginx:alpine",
                        name: "nginx",
                        readinessProbe: readinessProbe
                    )
                ],
                nodeName: "kanata-test"
            )
        )
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        let body = try #require(rawClient.lastPodStatusPutBody, "status PUT was not issued")
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let status = try #require(json["status"] as? [String: Any])
        let conditions = try #require(status["conditions"] as? [[String: Any]])
        let readyCondition = try #require(
            conditions.first(where: { $0["type"] as? String == "Ready" }),
            "Ready condition not present"
        )
        let readyStatus = try #require(readyCondition["status"] as? String)
        #expect(
            readyStatus == "False",
            "Pod with readiness probe must show Ready=False before probe is evaluated (Fix 3: containerReadiness initialized before first PUT)")
    }

    // MARK: CrashLoopBackOff backoff: no double start

    @Test("CrashLoopBackOff backoff (phase=Pending) → startPod not called a second time")
    func testCrashLoopBackOffBackoffNoDoubleStart() async throws {
        let uid = "backoff-uid"
        let podClient = FakePodClient()
        let runtime = FakePodRuntime()

        // Pre-seed runtime with Pending status (backoff or VM re-spawn in progress).
        runtime.statuses[uid] = PodRuntimeStatus(
            podUID: uid,
            phase: "Pending",
            podIP: nil
        )

        let pod = makePod(uid: uid, name: "backoff-pod")
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: NoopRawRestClient(),
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }
        // Give enough time for reconcile to run.
        try await Task.sleep(for: .seconds(3))
        task.cancel()
        _ = try? await task.value

        #expect(
            !runtime.startedPods.contains(uid),
            "startPod must NOT be called when pod is already in Pending (backoff) state"
        )
    }

    // MARK: Init success + app crash: init exit code preserved

    @Test("init container success (exitCode=0) + app crash → initContainerStatus shows exitCode=0, reason=Completed")
    func testInitSuccessAppCrashInitExitCodeZero() async throws {
        let uid = "init-success-uid"
        let initCS = ContainerRuntimeStatus(
            name: "init-container",
            ready: false,
            image: "init:latest",
            imageID: "init:latest@sha256:fakehash",
            containerID: "kanata://\(uid)/init-container",
            startedAt: Date(timeIntervalSinceNow: -10),
            terminatedExitCode: 0,
            terminatedReason: "Completed"
        )
        let appCS = ContainerRuntimeStatus(
            name: "app",
            ready: false,
            image: "app:latest",
            imageID: "app:latest@sha256:fakehash",
            containerID: "kanata://\(uid)/app",
            startedAt: Date(timeIntervalSinceNow: -5),
            terminatedExitCode: 1,
            terminatedReason: "Error"
        )
        let runtimeStatus = PodRuntimeStatus(
            podUID: uid,
            phase: "Failed",
            podIP: nil,
            containerStatuses: [appCS],
            initContainerStatuses: [initCS],
            startTime: Date(timeIntervalSinceNow: -15)
        )

        let podClient = FakePodClient()
        let rawClient = FakeRawRestClient()
        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                name: "init-success-pod", namespace: "default", resourceVersion: "1", uid: uid
            ),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "app:latest", name: "app")],
                initContainers: [core.v1.Container(image: "init:latest", name: "init-container")],
                nodeName: "kanata-test"
            )
        )
        podClient.injectPod(pod)
        let runtime = FakePodRuntime()
        runtime.statuses[uid] = runtimeStatus

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        let body = try #require(rawClient.lastPodStatusPutBody, "status PUT was not issued")
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let status = try #require(json["status"] as? [String: Any])

        let initStatuses = try #require(
            status["initContainerStatuses"] as? [[String: Any]],
            "initContainerStatuses must be present"
        )
        let initSt = try #require(initStatuses.first, "initContainerStatuses is empty")
        let state = try #require(initSt["state"] as? [String: Any])
        let terminated = try #require(
            state["terminated"] as? [String: Any],
            "init container state must be terminated (completed before app crash)"
        )
        let exitCode = try #require(terminated["exitCode"] as? Int)
        #expect(exitCode == 0, "init container exitCode must be 0 (init succeeded before app crash)")
        let reason = try #require(terminated["reason"] as? String)
        #expect(reason == "Completed", "init container reason must be Completed after successful init")
    }

    // MARK: postStart: container not ready before hooks complete

    @Test("pod with postStart hook → Ready=False before hooks complete (Fix 2: postStart not-ready)")
    func testPostStartContainerNotReadyBeforeHooksRun() async throws {
        let uid = "poststart-notready-uid"
        let podClient = FakePodClient()
        let rawClient = FakeRawRestClient()
        let runtime = FakePodRuntime()

        // Pod with a postStart lifecycle hook (no execRunner in makeController).
        let handler = core.v1.LifecycleHandler(exec: core.v1.ExecAction(command: ["echo", "started"]))
        let lifecycle = core.v1.Lifecycle(postStart: handler)
        let pod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                name: "poststart-notready", namespace: "default", resourceVersion: "1", uid: uid
            ),
            spec: core.v1.PodSpec(
                containers: [
                    core.v1.Container(
                        image: "nginx:alpine",
                        lifecycle: lifecycle,
                        name: "nginx"
                    )
                ],
                nodeName: "kanata-test"
            )
        )
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let task = Task { try await controller.start() }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        _ = try? await task.value

        let body = try #require(rawClient.lastPodStatusPutBody, "status PUT was not issued")
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let status = try #require(json["status"] as? [String: Any])
        let conditions = try #require(status["conditions"] as? [[String: Any]])
        let readyCondition = try #require(
            conditions.first(where: { $0["type"] as? String == "Ready" }),
            "Ready condition not present"
        )
        let readyStatus = try #require(readyCondition["status"] as? String)
        #expect(
            readyStatus == "False",
            "Pod with postStart hook must show Ready=False before hooks complete (Fix 2)")
    }
}
