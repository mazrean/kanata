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

    func createPod(namespace: String, _ pod: core.v1.Pod) async throws -> core.v1.Pod {
        if shouldThrowOnCreate {
            throw URLError(.cannotConnectToHost)
        }
        createdPods.append(pod)
        return pod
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
