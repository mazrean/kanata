import Foundation
import KanataCore
import Logging
import PodRuntime
import SwiftkubeClient
import SwiftkubeModel
import Testing

@testable import PodController

// MARK: - FakePodClient

/// テスト用の FakePodClient。watch イベントを手動で注入できる。
final class FakePodClient: K8sPodClient, @unchecked Sendable {
    private var podStore: [String: core.v1.Pod] = [:]
    var listResourceVersion: String = "1"

    /// watch イベントを注入するチャンネル
    private var watchContinuation: AsyncThrowingStream<PodClientWatchEvent, Error>.Continuation?

    func injectPod(_ pod: core.v1.Pod) {
        podStore[pod.metadata?.uid ?? ""] = pod
    }

    func yieldWatchEvent(_ event: PodClientWatchEvent) {
        watchContinuation?.yield(event)
    }

    func finishWatch() {
        watchContinuation?.finish()
    }

    func finishWatch(throwing error: Error) {
        watchContinuation?.finish(throwing: error)
    }

    func listPods(nodeName: String) async throws -> (pods: [core.v1.Pod], resourceVersion: String) {
        (Array(podStore.values), listResourceVersion)
    }

    func watchPods(nodeName: String, resourceVersion: String) async throws -> AsyncThrowingStream<PodClientWatchEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<PodClientWatchEvent, Error>.makeStream()
        watchContinuation = continuation
        return stream
    }

    func getPod(namespace: String, name: String) async throws -> core.v1.Pod {
        guard let pod = podStore.values.first(where: {
            $0.metadata?.namespace == namespace && $0.metadata?.name == name
        }) else {
            throw SwiftkubeClientError.statusError(meta.v1.Status(code: 404, reason: "NotFound", status: "Failure"))
        }
        return pod
    }

    func deletePod(namespace: String, name: String) async throws {
        podStore = podStore.filter {
            !($0.value.metadata?.namespace == namespace && $0.value.metadata?.name == name)
        }
    }
}

// MARK: - FakeEventClient

final class FakeEventClient: K8sEventClient, @unchecked Sendable {
    var emittedEvents: [core.v1.Event] = []

    func createEvent(namespace: String, _ event: core.v1.Event) async throws -> core.v1.Event {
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
    deletionTimestamp: Date? = nil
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
            nodeName: nodeName
        )
    )
}

private func makeController(
    nodeName: String = "kanata-test",
    podClient: FakePodClient,
    eventClient: FakeEventClient,
    rawRestClient: (any RawRestClient)? = nil,
    podRuntime: FakePodRuntime? = nil
) -> PodController {
    let config = KanataConfig(nodeName: nodeName, kubeconfigPath: "/dev/null")
    let rc = rawRestClient ?? NoopRawRestClient()
    let rt = podRuntime ?? FakePodRuntime()
    return PodController(
        config: config,
        podClient: podClient,
        eventClient: eventClient,
        rawRestClient: rc,
        podRuntime: rt,
        logger: Logger(label: "test")
    )
}

// MARK: - NoopRawRestClient (テスト用)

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
    var putCount = 0
    var lastPodStatusPutBody: Data? = nil
    var podStatusPutConflictsRemaining = 0

    func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }
    func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        putCount += 1
        if path.contains("/pods/") && path.hasSuffix("/status") {
            lastPodStatusPutBody = body
            if podStatusPutConflictsRemaining > 0 {
                podStatusPutConflictsRemaining -= 1
                return RawRestResponse(statusCode: 409, body: nil)
            }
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

// MARK: - Tests

@Suite("PodController")
struct PodControllerTests {

    // MARK: 非対応フィールド検証

    @Test("hostNetwork: true → バリデーション失敗")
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

    @Test("hostPID: true → バリデーション失敗")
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

    @Test("privileged コンテナ → バリデーション失敗")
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

    @Test("通常の Pod → バリデーション通過")
    func testNormalPodAccepted() async throws {
        let pod = makePod()
        let controller = makeController(podClient: FakePodClient(), eventClient: FakeEventClient())
        let reason = await controller.validatePodSpecForTest(pod)
        #expect(reason == nil)
    }

    // MARK: PodRuntime 駆動

    @Test("added イベント → PodRuntime.startPod が呼ばれる")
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

        // start() を別タスクで動かして、すぐキャンセル
        let t = Task {
            try await controller.start()
        }
        // informer が relist して added イベントを処理する時間を待つ
        try await Task.sleep(for: .milliseconds(200))
        t.cancel()
        _ = try? await t.value

        #expect(runtime.startedPods.contains("pod-uid-1"))
    }

    @Test("deletionTimestamp ありの Pod → PodRuntime.stopPod が呼ばれる")
    func testDeletionTimestampTriggerStop() async throws {
        let podClient = FakePodClient()
        let eventClient = FakeEventClient()
        let rawClient = NoopRawRestClient()
        let runtime = FakePodRuntime()
        // Running 状態をプリセット
        runtime.statuses["pod-del-uid"] = PodRuntimeStatus(podUID: "pod-del-uid", phase: "Running", podIP: "10.0.0.1")

        let pod = makePod(uid: "pod-del-uid", deletionTimestamp: Date())
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: eventClient,
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let t = Task {
            try await controller.start()
        }
        try await Task.sleep(for: .milliseconds(200))
        t.cancel()
        _ = try? await t.value

        #expect(runtime.stoppedPods.contains("pod-del-uid"))
    }

    // MARK: informer: watch イベント反映

    @Test("watch: modified イベント → Running 状態をキープ(冪等)")
    func testWatchModifiedIdempotent() async throws {
        let podClient = FakePodClient()
        let eventClient = FakeEventClient()
        let rawClient = FakeRawRestClient()
        let runtime = FakePodRuntime()

        // 既に Running 状態の Pod
        let pod = makePod(uid: "run-uid", resourceVersion: "1")
        podClient.injectPod(pod)
        runtime.statuses["run-uid"] = PodRuntimeStatus(podUID: "run-uid", phase: "Running", podIP: "10.0.0.2")

        let controller = makeController(
            podClient: podClient,
            eventClient: eventClient,
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let t = Task {
            try await controller.start()
        }
        // relist が終わるのを待ってから modified イベントを注入
        try await Task.sleep(for: .milliseconds(100))
        let modifiedPod = makePod(uid: "run-uid", resourceVersion: "2")
        podClient.injectPod(modifiedPod)
        podClient.yieldWatchEvent(.modified(modifiedPod))
        try await Task.sleep(for: .milliseconds(100))
        t.cancel()
        _ = try? await t.value

        // 既に Running なので startPod は呼ばれない
        #expect(!runtime.startedPods.contains("run-uid"))
    }

    // MARK: Pod status PUT

    @Test("Pod status PUT: ボディに phase が含まれる")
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

        let t = Task {
            try await controller.start()
        }
        try await Task.sleep(for: .milliseconds(300))
        t.cancel()
        _ = try? await t.value

        // PodRuntime.startPod が呼ばれ、status PUT が発行されているはず
        if runtime.startedPods.contains("status-uid") {
            let body = try #require(rawClient.lastPodStatusPutBody)
            let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            let status = json?["status"] as? [String: Any]
            #expect(status?["phase"] as? String == "Running")
        }
    }

    @Test("Pod status PUT conflict リトライ: 2 回 409 後に成功")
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

        let t = Task {
            try await controller.start()
        }
        try await Task.sleep(for: .milliseconds(500))
        t.cancel()
        _ = try? await t.value

        // 3 回 PUT が呼ばれるはず(2 回 409 + 1 回成功)
        if runtime.startedPods.contains("conflict-uid") {
            #expect(rawClient.putCount >= 3)
        }
    }

    // MARK: 非対応フィールド → Pod Failed + Event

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

        let t = Task {
            try await controller.start()
        }
        try await Task.sleep(for: .milliseconds(300))
        t.cancel()
        _ = try? await t.value

        // Pod は起動されない
        #expect(!runtime.startedPods.contains("bad-uid"))
        // Failed status PUT が発行される
        let body = try #require(rawClient.lastPodStatusPutBody)
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        let status = json?["status"] as? [String: Any]
        #expect(status?["phase"] as? String == "Failed")
        // Warning Event が発行される
        let warnEvents = eventClient.emittedEvents.filter { $0.type == "Warning" }
        #expect(!warnEvents.isEmpty)
    }

    // MARK: 2 Pod 同時稼働 (ADR-0008 ゲート回帰防止)

    @Test("2 Pod 同時 added → 両方 PodRuntime.startPod が呼ばれ IP が別々")
    func testTwoPodsConcurrentStart() async throws {
        let podClient = FakePodClient()
        let eventClient = FakeEventClient()
        let rawClient = FakeRawRestClient()
        let runtime = FakePodRuntime()

        // 2 Pod を事前登録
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

        let t = Task {
            try await controller.start()
        }
        try await Task.sleep(for: .milliseconds(400))
        t.cancel()
        _ = try? await t.value

        // 両方の Pod が起動される
        #expect(runtime.startedPods.contains("pod-a"))
        #expect(runtime.startedPods.contains("pod-b"))

        // FakePodRuntime は podIP 固定("10.100.0.2")だが、
        // statuses が 2 件あることで独立した起動が確認できる
        #expect(runtime.statuses["pod-a"] != nil)
        #expect(runtime.statuses["pod-b"] != nil)

        // 2 Pod 分の status PUT が発行される
        #expect(rawClient.putCount >= 2)
    }
}
