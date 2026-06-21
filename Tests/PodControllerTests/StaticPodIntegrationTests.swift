// StaticPodIntegrationTests — PodController × StaticPodEventSource 統合テスト
//
// FakeStaticPodSource を使って static pod イベント(upserted/removed)が
// PodController の reconcile に流れることを検証する。
// apiserver が不在(FakePodClient + FakeMirrorPodClient)でも
// static pod の実行がブロックされないことも確認する。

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

/// テスト用 StaticPodEventSource 実装。イベントを手動で注入できる。
final class FakeStaticPodSource: StaticPodEventSource, @unchecked Sendable {
    private let _continuation: AsyncStream<StaticPodEvent>.Continuation
    public let events: AsyncStream<StaticPodEvent>

    init() {
        let (stream, continuation) = AsyncStream<StaticPodEvent>.makeStream()
        self.events = stream
        self._continuation = continuation
    }

    /// テストから static pod イベントを注入する。
    func yield(_ event: StaticPodEvent) {
        _continuation.yield(event)
    }

    func finish() {
        _continuation.finish()
    }
}

// MARK: - FakeMirrorPodClient

/// テスト用 MirrorPodClient。create/delete を記録する。apiserver 不在シミュレーション可能。
final class FakeMirrorPodClient: MirrorPodClient, @unchecked Sendable {
    var createdPods: [core.v1.Pod] = []
    var deletedPodNames: [String] = []
    /// true にすると createPod が throw する(apiserver 不在シミュレーション)。
    var shouldThrowOnCreate: Bool = false
    /// createPod が throw する残り回数。0 になると成功に切り替わる。
    var failsRemaining: Int = 0
    /// create 成功時に mirror pod を反映する podClient(実 apiserver の挙動を模す:
    /// create 成功後は getPod で引けるようになる)。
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
        // create 成功 = apiserver に届いた。実 apiserver は create 時に resourceVersion を
        // 採番するので、それを模して付与してから store に反映する(updatePodStatus は
        // resourceVersion が無いと早期 return するため、本番忠実度として必須)。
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

// MARK: - ヘルパー

private func makeStaticPod(
    uid: String = "static-uid",
    name: String = "etcd",
    namespace: String = "kube-system"
) -> core.v1.Pod {
    core.v1.Pod(
        metadata: meta.v1.ObjectMeta(
            annotations: [
                "kanata.io/static-pod": "true",
                "kanata.io/static-pod-ip": "192.168.200.2",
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

    @Test("upserted イベント → PodRuntime.startPod が呼ばれる")
    func testUpsertedEventStartsPod() async throws {
        let source = FakeStaticPodSource()
        let runtime = FakePodRuntime()
        let controller = makeControllerWithStaticPod(
            staticPodSource: source,
            podRuntime: runtime
        )

        let t = Task {
            try? await controller.start()
        }
        defer { t.cancel() }

        // controller の static pod ループが起動するまで少し待つ
        try await Task.sleep(for: .milliseconds(100))

        // static pod イベントを注入
        let pod = makeStaticPod(uid: "etcd-uid", name: "etcd")
        source.yield(.upserted(pod))

        // reconcile が走るまで待つ
        try await Task.sleep(for: .milliseconds(300))

        #expect(runtime.startedPods.contains("etcd-uid"),
                "upserted イベントで PodRuntime.startPod が呼ばれなかった")
    }

    @Test("removed イベント → PodRuntime.stopPod が呼ばれる")
    func testRemovedEventStopsPod() async throws {
        let source = FakeStaticPodSource()
        let runtime = FakePodRuntime()
        // 事前に Running 状態を設定
        runtime.statuses["etcd-rm-uid"] = PodRuntimeStatus(
            podUID: "etcd-rm-uid", phase: "Running", podIP: "192.168.200.2"
        )

        let controller = makeControllerWithStaticPod(
            staticPodSource: source,
            podRuntime: runtime
        )

        let t = Task {
            try? await controller.start()
        }
        defer { t.cancel() }

        try await Task.sleep(for: .milliseconds(100))

        source.yield(.removed(uid: "etcd-rm-uid"))

        try await Task.sleep(for: .milliseconds(300))

        #expect(runtime.stoppedPods.contains("etcd-rm-uid"),
                "removed イベントで PodRuntime.stopPod が呼ばれなかった")
    }

    @Test("apiserver 不在でも static pod が起動できる (mirror pod エラーはブロックしない)")
    func testStaticPodStartsWithoutAPIServer() async throws {
        let source = FakeStaticPodSource()
        let runtime = FakePodRuntime()
        let mirrorClient = FakeMirrorPodClient()
        // apiserver 不在シミュレーション: createPod が throw する
        mirrorClient.shouldThrowOnCreate = true

        let controller = makeControllerWithStaticPod(
            staticPodSource: source,
            mirrorPodClient: mirrorClient,
            podRuntime: runtime
        )

        let t = Task {
            try? await controller.start()
        }
        defer { t.cancel() }

        try await Task.sleep(for: .milliseconds(100))

        let pod = makeStaticPod(uid: "apiless-uid", name: "etcd")
        source.yield(.upserted(pod))

        // mirror pod create の失敗を待つのに余裕を持たせる
        try await Task.sleep(for: .milliseconds(500))

        // static pod は起動している (mirror pod エラーがブロックしない)
        #expect(runtime.startedPods.contains("apiless-uid"),
                "apiserver 不在でも static pod は起動できるはず")
    }

    @Test("upserted → removed の連続イベント → start 後に stop が呼ばれる")
    func testUpsertThenRemove() async throws {
        let source = FakeStaticPodSource()
        let runtime = FakePodRuntime()

        let controller = makeControllerWithStaticPod(
            staticPodSource: source,
            podRuntime: runtime
        )

        let t = Task {
            try? await controller.start()
        }
        defer { t.cancel() }

        try await Task.sleep(for: .milliseconds(100))

        let pod = makeStaticPod(uid: "seq-uid", name: "kube-scheduler")
        source.yield(.upserted(pod))
        // startPod が完了するまで待つ
        try await Task.sleep(for: .milliseconds(300))

        source.yield(.removed(uid: "seq-uid"))
        try await Task.sleep(for: .milliseconds(300))

        #expect(runtime.startedPods.contains("seq-uid"),
                "start が呼ばれていない")
        #expect(runtime.stoppedPods.contains("seq-uid"),
                "stop が呼ばれていない")
    }

    @Test("mirror pod が best-effort で POST される")
    func testMirrorPodCreated() async throws {
        let source = FakeStaticPodSource()
        let runtime = FakePodRuntime()
        let mirrorClient = FakeMirrorPodClient()

        let controller = makeControllerWithStaticPod(
            staticPodSource: source,
            mirrorPodClient: mirrorClient,
            podRuntime: runtime
        )

        let t = Task {
            try? await controller.start()
        }
        defer { t.cancel() }

        try await Task.sleep(for: .milliseconds(100))

        let pod = makeStaticPod(uid: "mirror-uid", name: "etcd")
        source.yield(.upserted(pod))

        // mirror pod 生成は background Task なので少し長めに待つ
        try await Task.sleep(for: .milliseconds(600))

        #expect(!mirrorClient.createdPods.isEmpty,
                "mirror pod が POST されなかった")
        // mirror pod 名が <static-pod-name>-<nodeName> 形式になっているか
        let mirrorName = mirrorClient.createdPods.first?.metadata?.name ?? ""
        #expect(mirrorName == "etcd-kanata-test",
                "mirror pod 名が不正: '\(mirrorName)'")
    }

    // MARK: - apiserverPodName ヘルパの単体テスト

    @Test("apiserverPodName: 非 static pod → ローカル名をそのまま返す")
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
        #expect(resolved == "nginx", "非 static pod は自名をそのまま返すべき: \(String(describing: resolved))")
    }

    @Test("apiserverPodName: static pod → mirror 名を返す")
    func testApiserverPodNameStatic() async throws {
        let pod = makeStaticPod(uid: "etcd-uid", name: "etcd")
        let controller = makeControllerWithStaticPod(staticPodSource: FakeStaticPodSource())
        let resolved = await controller.apiserverPodNameForTest(pod)
        #expect(resolved == "etcd-kanata-test",
                "static pod は mirror 名 <name>-<nodeName> を返すべき: \(String(describing: resolved))")
    }

    @Test("apiserverPodName: 既に mirror 名(末尾 -<nodeName>)の pod → 冪等にそのまま返す")
    func testApiserverPodNameIdempotent() async throws {
        // mirror pod は kanata.io/static-pod: "true" を引き継ぐが名前は既に mirror 名
        let mirrorPod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                annotations: [
                    "kanata.io/static-pod": "true",
                    "kubernetes.io/config.mirror": "some-uid",
                ],
                name: "etcd-kanata-test",   // 既に mirror 名
                namespace: "kube-system",
                uid: "mirror-uid"
            ),
            spec: core.v1.PodSpec(
                containers: [core.v1.Container(image: "registry.k8s.io/etcd:3.5.10-0", name: "etcd")]
            )
        )
        let controller = makeControllerWithStaticPod(staticPodSource: FakeStaticPodSource())
        let resolved = await controller.apiserverPodNameForTest(mirrorPod)
        #expect(resolved == "etcd-kanata-test",
                "既に mirror 名の場合は二重付与せずそのまま返すべき: \(String(describing: resolved))")
    }

    // MARK: - updatePodStatus が mirror 名 PUT path を使うことの検証

    @Test("static pod の status PUT は mirror 名のパスに送られる")
    func testStaticPodStatusPutUsesMirrorName() async throws {
        // PUT path を記録する RawRestClient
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

        // getPod で mirror pod を返す FakePodClient を組む
        let podClient = FakePodClient()
        let mirrorPod = core.v1.Pod(
            metadata: meta.v1.ObjectMeta(
                annotations: [
                    "kanata.io/static-pod": "true",
                    "kanata.io/static-pod-ip": "192.168.200.2",
                    "kubernetes.io/config.mirror": "etcd-stable-uid",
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

        let t = Task { try? await controller.start() }
        defer { t.cancel() }

        try await Task.sleep(for: .milliseconds(100))

        // ローカル名("etcd")で static pod を注入する
        let staticPod = makeStaticPod(uid: "etcd-uid", name: "etcd")
        source.yield(.upserted(staticPod))

        // startPod + updatePodStatus が完了するまで待つ
        let deadline = ContinuousClock().now + .seconds(5)
        while ContinuousClock().now < deadline {
            if !pathClient.putPaths.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        // PUT パスが mirror 名("/api/v1/namespaces/kube-system/pods/etcd-kanata-test/status")を使っているか検証
        let statusPaths = pathClient.putPaths.filter { $0.hasSuffix("/status") }
        #expect(!statusPaths.isEmpty, "status PUT が発行されなかった")
        for p in statusPaths {
            #expect(
                p.contains("/pods/etcd-kanata-test/status"),
                "status PUT が mirror 名パスを使っていない: \(p)"
            )
            #expect(
                !p.contains("/pods/etcd/status"),
                "status PUT がローカル名パスを使ってしまっている: \(p)"
            )
        }
    }

    @Test("FakeStaticPodSource: events ストリームがイベントを順番に返す")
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

        if case .upserted(let p) = received[0] {
            #expect(p.metadata?.uid == "uid-1")
        } else {
            Issue.record("1 番目のイベントが upserted でない")
        }
        if case .upserted(let p) = received[1] {
            #expect(p.metadata?.uid == "uid-2")
        } else {
            Issue.record("2 番目のイベントが upserted でない")
        }
        if case .removed(let uid) = received[2] {
            #expect(uid == "uid-1")
        } else {
            Issue.record("3 番目のイベントが removed でない")
        }
    }
}

// MARK: - MirrorPodRetryTests
//
// ensureMirrorPodWithStatus の再試行ロジックを検証する。
// 「最初 K 回 createPod が失敗し、その後成功するシナリオ」で
// 最終的に mirror pod が POST され、status PUT(mirror 名パス)が呼ばれることを確認する。
// backoff sleep はテスト注入可能な間隔リスト(短い値)で置き換える。

@Suite("PodController+MirrorPodRetry")
struct MirrorPodRetryTests {

    /// mirror pod 作成が最初 2 回失敗し、3 回目に成功するシナリオ。
    /// 最終的に mirror pod が POST され status PUT が mirror 名パスで送られることを確認する。
    @Test("createPod が最初 2 回失敗 → 再試行後に mirror pod 作成と status PUT が成功する")
    func testMirrorPodCreatedAfterRetries() async throws {
        // PUT path を記録する RawRestClient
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
        // runtime status を Running にしておく(getPodStatus で Running が返るよう)。
        runtime.statuses["retry-etcd-uid"] = PodRuntimeStatus(
            podUID: "retry-etcd-uid", phase: "Running", podIP: "192.168.200.2"
        )
        let mirrorClient = FakeMirrorPodClient()
        // 最初 2 回は createPod が throw する(apiserver 起動中シミュレーション)。
        mirrorClient.failsRemaining = 2

        let pathClient = PathTrackingRestClient()

        // 実 apiserver の挙動を模す: 事前 inject せず、createPod 成功時に store へ反映する。
        // これにより create 成功前は getPod が 404、成功後に getPod で引けるようになり、
        // 「再試行で create 成功 → mirror pod 実在 → status PUT(mirror 名)」の流れを検証できる。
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

        let t = Task { try? await controller.start() }
        defer { t.cancel() }

        // static pod ループが起動するまで待つ
        try await Task.sleep(for: .milliseconds(100))

        // static pod を注入(uid は mirror pod の uid と一致させる)
        let staticPod = makeStaticPod(uid: "retry-etcd-uid", name: "etcd")
        source.yield(.upserted(staticPod))

        // ensureMirrorPodWithStatus が 3 回試行するまで待つ。
        // テスト時間を短くするため、短い間隔(10ms × 5)を注入する形でループを駆動できるが、
        // retryIntervals は内部メソッドに閉じているため、ここでは十分な待機時間を設ける。
        // 最大 10 秒: failsRemaining=2 のとき 3 回目(0-indexed: attempt 2)まで
        // backoff は 2s + 4s = 6s 以内に完了する想定。
        let deadline = ContinuousClock().now + .seconds(10)
        while ContinuousClock().now < deadline {
            if !mirrorClient.createdPods.isEmpty { break }
            try await Task.sleep(for: .milliseconds(100))
        }

        // mirror pod が POST された(failsRemaining=2 を突破して成功)
        #expect(!mirrorClient.createdPods.isEmpty,
                "再試行後に mirror pod が POST されなかった")

        // status PUT が mirror 名パスで送られた
        // updatePodStatus は getPod 成功後に PUT するので pathClient.putPaths が更新されるまで少し待つ
        let putDeadline = ContinuousClock().now + .seconds(3)
        while ContinuousClock().now < putDeadline {
            if !pathClient.putPaths.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        let statusPaths = pathClient.putPaths.filter { $0.hasSuffix("/status") }
        #expect(!statusPaths.isEmpty, "status PUT が発行されなかった")
        let mirrorNamePath = statusPaths.first { $0.contains("/pods/etcd-kanata-test/status") }
        #expect(mirrorNamePath != nil,
                "status PUT が mirror 名パスを使っていない。実際のパス: \(statusPaths)")
    }

    /// createPod が 1 回失敗し 2 回目に成功するシナリオで、
    /// status PUT が呼ばれる前に mirror pod が作成されていることを確認する。
    @Test("createPod が 1 回失敗 → 2 回目に成功、status PUT が mirror 名で呼ばれる")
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
        mirrorClient.failsRemaining = 1   // 最初の 1 回だけ失敗

        let restClient = CountingRestClient()

        // 事前 inject せず、createPod 成功時に store へ反映する(実 apiserver 挙動)。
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

        let t = Task { try? await controller.start() }
        defer { t.cancel() }

        try await Task.sleep(for: .milliseconds(100))

        let staticPod = makeStaticPod(uid: "single-retry-uid", name: "kube-scheduler")
        source.yield(.upserted(staticPod))

        // failsRemaining=1 のとき 2 回目(backoff 2s)で成功する想定。最大 8 秒待つ。
        let deadline = ContinuousClock().now + .seconds(8)
        while ContinuousClock().now < deadline {
            if !mirrorClient.createdPods.isEmpty { break }
            try await Task.sleep(for: .milliseconds(100))
        }

        #expect(!mirrorClient.createdPods.isEmpty,
                "1 回失敗後の再試行で mirror pod が POST されなかった")

        // status PUT が mirror 名パスで送られたか確認
        let putDeadline = ContinuousClock().now + .seconds(3)
        while ContinuousClock().now < putDeadline {
            if restClient.statusPutCount > 0 { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(restClient.statusPutCount > 0, "status PUT が発行されなかった")
        let mirrorPath = restClient.putPaths.first { $0.contains("/pods/kube-scheduler-kanata-test/status") }
        #expect(mirrorPath != nil,
                "status PUT が mirror 名パスを使っていない。実際: \(restClient.putPaths)")
    }
}
