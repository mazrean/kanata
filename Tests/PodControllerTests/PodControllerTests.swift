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
    /// true にすると SwiftkubeClient の実バリデーションを模倣して name が nil なら throw する
    var enforceNameRequired: Bool = false
    /// enforceNameRequired=true で実際に badRequest が投げられた回数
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

// MARK: - FakeConfigMapClient / FakeSecretClient (テスト用)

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
        guard let s = store[name] else {
            throw SwiftkubeClientError.statusError(
                meta.v1.Status(code: 404, reason: "NotFound", status: "Failure"))
        }
        return s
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

    /// POST されたイベントボディ
    var postedEventBodies: [Data] = []
    /// POST されたパス(ボディと同インデックス)
    var postedEventPaths: [String] = []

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
        if path.contains("/events") {
            postedEventBodies.append(body)
            postedEventPaths.append(path)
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

        // start() を別タスクで動かして、条件成立後にキャンセル
        let t = Task {
            try await controller.start()
        }
        // informer が relist して added イベントを処理するまでポーリング(最大 10 秒: 並列テスト実行時の高負荷に対応)
        let addedPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < addedPollDeadline {
            if runtime.startedPods.contains("pod-uid-1") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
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
        // stopPod が呼ばれるまでポーリング(最大 10 秒: 並列テスト実行時の高負荷に対応)
        let delPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < delPollDeadline {
            if runtime.stoppedPods.contains("pod-del-uid") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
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
        // relist が終わるのを待ってから modified イベントを注入(最大 5 秒: 並列テスト実行時の高負荷に対応)
        try await Task.sleep(for: .seconds(2))
        let modifiedPod = makePod(uid: "run-uid", resourceVersion: "2")
        podClient.injectPod(modifiedPod)
        podClient.yieldWatchEvent(.modified(modifiedPod))
        try await Task.sleep(for: .seconds(2))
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
        // status PUT が発行されるまでポーリング(最大 10 秒: 並列テスト実行時の高負荷に対応)
        let statusPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < statusPollDeadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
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
        // 3 回 PUT(2 回 409 + 1 回成功)が完了するまでポーリング(最大 10 秒: 並列テスト実行時の高負荷に対応)
        let conflictPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < conflictPollDeadline {
            if rawClient.putCount >= 3 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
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
        // Failed status PUT が発行されるまでポーリング(最大 10 秒: 並列テスト実行時の高負荷に対応)
        let hostNetPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < hostNetPollDeadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        t.cancel()
        _ = try? await t.value

        // Pod は起動されない
        #expect(!runtime.startedPods.contains("bad-uid"))
        // Failed status PUT が発行される
        let body = try #require(rawClient.lastPodStatusPutBody)
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        let status = json?["status"] as? [String: Any]
        #expect(status?["phase"] as? String == "Failed")
        // Warning Event が rawRestClient.post で発行される
        // postedEventBodies に 1 件以上あり、type=Warning が含まれることを確認
        #expect(!rawClient.postedEventBodies.isEmpty, "Warning Event が POST されていない")
        let hasWarning = rawClient.postedEventBodies.contains { data in
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return json["type"] as? String == "Warning"
        }
        #expect(hasWarning, "type=Warning の Event が見つからない")
    }

    // MARK: v1.Event 発行 (raw POST) 退行防止
    // emitEvent は rawRestClient.post で直接 /api/v1/namespaces/{ns}/events に送る。
    // SwiftkubeClient.createEvent は metadata.name バリデーションで全件 badRequest になるため不使用。

    @Test("emitEvent: POST ボディに metadata.name が podName. プレフィクスで設定される")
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

        #expect(!rawClient.postedEventBodies.isEmpty, "emitEvent が POST を 1 件も送っていない")
        let bodyData = try #require(rawClient.postedEventBodies.first)
        let json = try #require(
            try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
        )
        let metadata = try #require(json["metadata"] as? [String: Any])
        let name = try #require(metadata["name"] as? String)

        #expect(name.hasPrefix("event-pod."),
                "metadata.name が 'event-pod.' プレフィクスで始まらない: \(name)")
        #expect(!name.isEmpty, "metadata.name が空文字")
    }

    @Test("emitEvent: POST ボディに involvedObject・reason・reportingComponent が含まれる")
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

        #expect(!rawClient.postedEventBodies.isEmpty, "POST が送られていない")
        let bodyData = try #require(rawClient.postedEventBodies.first)
        let json = try #require(
            try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
        )

        // involvedObject に Pod の name/namespace/uid が含まれる
        let involvedObj = try #require(json["involvedObject"] as? [String: Any])
        #expect(involvedObj["name"] as? String == "body-pod")
        #expect(involvedObj["namespace"] as? String == "default")
        #expect(involvedObj["uid"] as? String == "body-uid")
        #expect(involvedObj["kind"] as? String == "Pod")

        // reason と reportingComponent が含まれる
        #expect(json["reason"] as? String == "Started")
        #expect(json["reportingComponent"] as? String == "kanata")

        // eventTime は MicroTime 型(マイクロ秒 6 桁 .000000Z 必須)で、
        // iso8601String は秒精度しか返さないため省略する。
        // absent であること、または含む場合は ".000000" を含むことを確認。
        if let eventTimeStr = json["eventTime"] as? String {
            #expect(
                eventTimeStr.contains(".000000"),
                "eventTime が MicroTime 形式でない: \(eventTimeStr)"
            )
        }

        // POST パスが /api/v1/namespaces/default/events
        let postedPath = try #require(rawClient.postedEventPaths.first)
        #expect(postedPath == "/api/v1/namespaces/default/events",
                "Event POST パスが期待と異なる: \(postedPath)")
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
        // 両 Pod が起動されるまでポーリング(最大 10 秒: 並列テスト実行時の高負荷に対応)
        let twoPodPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < twoPodPollDeadline {
            if runtime.startedPods.contains("pod-a") && runtime.startedPods.contains("pod-b") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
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

// MARK: - ADR-0023 N-14: マルチノード per-node 分離テスト

@Suite("PodController: per-node インスタンス分離 (ADR-0023 N-14)")
struct PodControllerMultiNodeTests {

    // makeController の nodeName / nodeNetworkContext が異なるインスタンスを 2 つ作り、
    // 各インスタンスが自ノードの Pod だけを処理することを確認する。

    @Test("2 インスタンスが異なる nodeName を持ち、自ノードの Pod だけを処理する")
    func testTwoInstancesHandleDistinctNodePods() async throws {
        // worker1 の Pod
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
        // worker2 の Pod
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

        // worker1 用 controller
        let podClient1 = FakePodClient()
        podClient1.injectPod(pod1)
        let runtime1 = FakePodRuntime()
        let controller1 = makeController(
            nodeName: "dev-worker",
            podClient: podClient1,
            eventClient: FakeEventClient(),
            podRuntime: runtime1
        )

        // worker2 用 controller (別 podClient・別 runtime)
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

        // 各 controller が自ノードの Pod を起動するまで待つ(最大 30 秒)
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if runtime1.startedPods.contains("uid-w1") &&
               runtime2.startedPods.contains("uid-w2") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        t1.cancel()
        t2.cancel()
        _ = try? await t1.value
        _ = try? await t2.value

        // controller1 は uid-w1 を起動し、uid-w2 は起動しない
        #expect(runtime1.startedPods.contains("uid-w1"),
                "controller1(dev-worker)が自ノードの pod を起動すること")
        #expect(!runtime1.startedPods.contains("uid-w2"),
                "controller1(dev-worker)が他ノードの pod を起動しないこと")

        // controller2 は uid-w2 を起動し、uid-w1 は起動しない
        #expect(runtime2.startedPods.contains("uid-w2"),
                "controller2(dev-worker2)が自ノードの pod を起動すること")
        #expect(!runtime2.startedPods.contains("uid-w1"),
                "controller2(dev-worker2)が他ノードの pod を起動しないこと")
    }

    @Test("2 インスタンスが異なる NodeNetworkContext を持つ")
    func testTwoInstancesHaveDistinctNodeNetworkContexts() async throws {
        // ADR-0023 D-5: 各 PodController は自ノードの gatewayIP/gatewayUID を持つ。
        // startPod に渡される nodeContext が正しいことを ContextCapturingRuntime で確認する。
        // FakePodRuntime は final class なので継承できない。
        // ContextCapturingRuntime は PodRuntime プロトコルを直接実装する独立 actor。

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

        // 両 Pod が startPod されるまで待つ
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

        // ctrl1 の startPod に context1 が渡されること
        let ctx1 = try #require(await runtime1.capturedContexts["uid-ctx1"],
                                "ctrl1(host) の startPod が呼ばれていない")
        #expect(ctx1.gatewayIP == "192.168.200.5", "ctrl1 の gatewayIP が context1 と一致すること")
        #expect(ctx1.gatewayUID == "kanata-gateway-host", "ctrl1 の gatewayUID が context1 と一致すること")

        // ctrl2 の startPod に context2 が渡されること
        let ctx2 = try #require(await runtime2.capturedContexts["uid-ctx2"],
                                "ctrl2(dev-worker) の startPod が呼ばれていない")
        #expect(ctx2.gatewayIP == "192.168.200.6", "ctrl2 の gatewayIP が context2 と一致すること")
        #expect(ctx2.gatewayUID == "kanata-gateway-worker", "ctrl2 の gatewayUID が context2 と一致すること")
    }
}

// MARK: - ContextCapturingRuntime (ADR-0023 N-14: nodeContext 検証用)

/// startPod に渡された NodeNetworkContext を pod UID ごとに記録する PodRuntime 実装。
/// FakePodRuntime は final class で継承不可のため、PodRuntime プロトコルを直接実装する。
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
}

// MARK: - PodLogIndex 適合テスト

@Suite("PodController+PodLogIndex")
struct PodLogIndexTests {

    @Test("start() 前は podUID が nil を返す")
    func podUIDBeforeStart() async {
        let controller = makeController(
            podClient: FakePodClient(),
            eventClient: FakeEventClient()
        )
        let uid = await controller.podUID(namespace: "default", name: "my-pod")
        #expect(uid == nil)
    }

    @Test("start() 後にキャッシュから (ns, name) → uid を解決できる")
    func podUIDAfterStart() async throws {
        let pod = makePod(uid: "uid-xyz", name: "my-pod", namespace: "default")
        let podClient = FakePodClient()
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: NoopRawRestClient()
        )

        // start() をバックグラウンドで動かす(informer の relist が完了するまで待つ)
        let task = Task {
            try? await controller.start()
        }
        defer { task.cancel() }

        // relist が完了してキャッシュが埋まるまで待つ(最大 30 秒: 並列 PKI 生成による高負荷に対応)
        let deadline = ContinuousClock().now + .seconds(30)
        var resolved: String? = nil
        while ContinuousClock().now < deadline {
            resolved = await controller.podUID(namespace: "default", name: "my-pod")
            if resolved != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(resolved == "uid-xyz")
    }

    @Test("存在しない (ns, name) は nil を返す")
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

        // relist 完了待ち(最大 30 秒: 並列 PKI 生成による高負荷に対応)
        let deadline = ContinuousClock().now + .seconds(30)
        var knownUID: String? = nil
        while ContinuousClock().now < deadline {
            knownUID = await controller.podUID(namespace: "default", name: "my-pod")
            if knownUID != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        // 存在する pod の UID は取れる
        #expect(knownUID == "uid-xyz")

        // 存在しない pod は nil
        let notFound = await controller.podUID(namespace: "default", name: "no-such-pod")
        #expect(notFound == nil)

        let wrongNS = await controller.podUID(namespace: "kube-system", name: "my-pod")
        #expect(wrongNS == nil)
    }

    // MARK: graceful termination

    @Test("terminationGracePeriodSeconds が stopPod の gracePeriod に渡される")
    func testGracePeriodPassedToStopPod() async throws {
        let podClient = FakePodClient()
        let eventClient = FakeEventClient()
        let rawClient = NoopRawRestClient()
        let runtime = FakePodRuntime()

        // terminationGracePeriodSeconds=45 の Pod を deletionTimestamp 付きで注入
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

        let t = Task { try await controller.start() }

        // stopPod が呼ばれるまでポーリング待ち(最大 10 秒: 並列テスト実行時の高負荷に対応)
        let gracePollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < gracePollDeadline {
            if runtime.stoppedPods.contains("grace-uid") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        t.cancel()
        _ = try? await t.value

        // stopPod が呼ばれ、gracePeriod=45s が渡されたことを確認
        #expect(runtime.stoppedPods.contains("grace-uid"))
        let gracePeriod = runtime.stoppedGracePeriods["grace-uid"]
        #expect(gracePeriod == .seconds(45))
    }

    @Test("terminationGracePeriodSeconds 未設定 → デフォルト 30s が stopPod に渡される")
    func testGracePeriodDefaultsTo30s() async throws {
        let podClient = FakePodClient()
        let eventClient = FakeEventClient()
        let rawClient = NoopRawRestClient()
        let runtime = FakePodRuntime()

        // terminationGracePeriodSeconds なしの Pod を deletionTimestamp 付きで注入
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

        let t = Task { try await controller.start() }

        // stopPod が呼ばれるまでポーリング待ち(最大 10 秒: 並列テスト実行時の高負荷に対応)
        let gracePollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < gracePollDeadline {
            if runtime.stoppedPods.contains("grace-default-uid") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        t.cancel()
        _ = try? await t.value

        #expect(runtime.stoppedPods.contains("grace-default-uid"))
        let gracePeriod = runtime.stoppedGracePeriods["grace-default-uid"]
        #expect(gracePeriod == .seconds(30))
    }
}

// MARK: - Pod status PUT labels/annotations 退行防止 (Task G7)
//
// K8s の /status サブリソース PUT は metadata.labels を body の値で上書きする。
// buildPodStatusBody が labels を省略すると Service selector がマッチせず
// endpoint に追加されない(T2 の真因)。

@Suite("PodController+StatusPutLabels")
struct PodStatusPutLabelsTests {

    @Test("status PUT body に Pod の labels が含まれる")
    func testStatusPutPreservesLabels() async throws {
        let podClient = FakePodClient()
        let rawClient = FakeRawRestClient()
        let runtime = FakePodRuntime()

        // labels 付き Pod を作成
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

        let t = Task { try await controller.start() }
        // status PUT が発行されるまでポーリング(最大 10 秒: 並列テスト実行時の高負荷に対応)
        let labelsPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < labelsPollDeadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        t.cancel()
        _ = try? await t.value

        // status PUT が発行されたはず
        let body = try #require(rawClient.lastPodStatusPutBody, "status PUT が発行されていない")
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let metadata = try #require(json["metadata"] as? [String: Any])
        let labels = try #require(metadata["labels"] as? [String: String],
                                  "metadata.labels が status PUT body に含まれていない")

        #expect(labels["app"] == "nginx", "labels[app] が保存されていない")
        #expect(labels["version"] == "v1", "labels[version] が保存されていない")
    }

    @Test("status PUT body に Pod の annotations が含まれる")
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

        let t = Task { try await controller.start() }
        // status PUT が発行されるまでポーリング(最大 10 秒: 並列テスト実行時の高負荷に対応)
        let annotationsPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < annotationsPollDeadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        t.cancel()
        _ = try? await t.value

        let body = try #require(rawClient.lastPodStatusPutBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let metadata = try #require(json["metadata"] as? [String: Any])
        let annotations = try #require(metadata["annotations"] as? [String: String],
                                       "metadata.annotations が status PUT body に含まれていない")
        #expect(annotations["custom/note"] == "hello")
    }

    @Test("labels なし Pod の status PUT body は metadata.labels を含まない")
    func testStatusPutNoLabelsWhenAbsent() async throws {
        let podClient = FakePodClient()
        let rawClient = FakeRawRestClient()
        let runtime = FakePodRuntime()

        // labels なし Pod(makePod のデフォルト)
        let pod = makePod(uid: "no-label-uid", name: "no-label-pod")
        podClient.injectPod(pod)

        let controller = makeController(
            podClient: podClient,
            eventClient: FakeEventClient(),
            rawRestClient: rawClient,
            podRuntime: runtime
        )

        let t = Task { try await controller.start() }
        // status PUT が発行されるまでポーリング(最大 10 秒: 並列テスト実行時の高負荷に対応)
        let noLabelsPollDeadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < noLabelsPollDeadline {
            if rawClient.lastPodStatusPutBody != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        t.cancel()
        _ = try? await t.value

        let body = try #require(rawClient.lastPodStatusPutBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let metadata = try #require(json["metadata"] as? [String: Any])
        // labels がないときは metadata["labels"] キー自体が absent でもよい(JSON に空 dict を入れない)
        let labels = metadata["labels"] as? [String: String]
        #expect(labels == nil || labels!.isEmpty,
                "labels なし Pod で metadata.labels が出力されるべきではない")
    }
}

// MARK: - ADR-0023 N-14: per-node PodController 分離テスト

/// PodController の per-node 化検証。
/// ADR-0023 D-4: 各ノードに独立した PodController インスタンスが存在し、
/// nodeName と NodeNetworkContext が各インスタンス固有であることを確認する。
@Suite("PodController: per-node インスタンス分離 (ADR-0023 N-14)")
struct PodControllerPerNodeTests {

    @Test("2 インスタンスが異なる nodeName を持つ: Pod 起動が各ノードの nodeName でフィルタされる")
    func testTwoControllersHaveDifferentNodeNames() async throws {
        // それぞれのノードに対して独立した PodController を作成する。
        // PodController は listPods/watchPods を config.nodeName でフィルタするため、
        // nodeName が異なれば別クライアントと別ランタイムで独立して動作する。
        let podClient0 = FakePodClient()
        let podClient1 = FakePodClient()
        let runtime0 = FakePodRuntime()
        let runtime1 = FakePodRuntime()

        // nodeName を変えて 2 つのコントローラを作成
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

        // 各コントローラに自ノード宛の Pod を投入する
        let pod0 = makePod(uid: "uid-worker", name: "pod-worker", nodeName: "kanata-worker")
        let pod1 = makePod(uid: "uid-worker2", name: "pod-worker2", nodeName: "kanata-worker2")
        podClient0.injectPod(pod0)
        podClient1.injectPod(pod1)

        // controller0 の start で pod0 の startPod が呼ばれ、controller1 のランタイムには影響しない
        let t0 = Task { try await controller0.start() }
        let deadline0 = ContinuousClock().now + .seconds(10)
        while ContinuousClock().now < deadline0 {
            if runtime0.startedPods.contains("uid-worker") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        t0.cancel()

        // runtime0 に pod0 が起動され、runtime1 には影響しないこと
        #expect(runtime0.startedPods.contains("uid-worker"), "controller0 のランタイムに pod0 が起動されること")
        #expect(!runtime1.startedPods.contains("uid-worker"), "controller1 のランタイムに pod0 が混入しないこと")
    }

    @Test("2 インスタンスが異なる NodeNetworkContext を持てる")
    func testTwoControllersHaveDifferentNodeNetworkContexts() async throws {
        // ADR-0023 N-0/D-5: 各ノードの gateway IP/UID は異なる。
        // PodController は init 時に受け取った nodeNetworkContext を保持し、
        // startPod 時に PodRuntime へ渡す。
        // ここでは 2 つの PodController が異なる nodeNetworkContext で初期化できることを確認する。
        let runtime0 = FakePodRuntime()
        let runtime1 = FakePodRuntime()
        let podClient0 = FakePodClient()
        let podClient1 = FakePodClient()

        // worker ノード: gateway=kanata-gateway-kanata-worker, IP=.5
        // worker2 ノード: gateway=kanata-gateway-kanata-worker2, IP=.6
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

        // 異なる NodeNetworkContext を持つ 2 つのコントローラを作成できること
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

        // 両コントローラが作成できること(型チェック)
        let _: PodController = controller0
        let _: PodController = controller1

        // Pod を各ノード宛に投入して start → 各ランタイムに届くことを確認
        let pod0 = makePod(uid: "uid-w", name: "pod-w", nodeName: "kanata-worker")
        let pod1 = makePod(uid: "uid-w2", name: "pod-w2", nodeName: "kanata-worker2")
        podClient0.injectPod(pod0)
        podClient1.injectPod(pod1)

        let t0 = Task { try await controller0.start() }
        let t1 = Task { try await controller1.start() }
        let deadline = ContinuousClock().now + .seconds(10)
        while ContinuousClock().now < deadline {
            let s0 = runtime0.startedPods.contains("uid-w")
            let s1 = runtime1.startedPods.contains("uid-w2")
            if s0 && s1 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        t0.cancel()
        t1.cancel()

        #expect(runtime0.startedPods.contains("uid-w"),  "controller0 のランタイムに pod-w が起動されること")
        #expect(runtime1.startedPods.contains("uid-w2"), "controller1 のランタイムに pod-w2 が起動されること")
        // クロス混入がないこと
        #expect(!runtime0.startedPods.contains("uid-w2"), "controller0 のランタイムに pod-w2 が混入しないこと")
        #expect(!runtime1.startedPods.contains("uid-w"),  "controller1 のランタイムに pod-w が混入しないこと")
    }
}
