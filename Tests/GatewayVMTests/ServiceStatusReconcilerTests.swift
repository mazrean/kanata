// ServiceStatusReconcilerTests — ServiceStatusReconciler と VIPAllocator のユニットテスト
//
// K8sServiceClient と RawRestClient をスタブ化し、
// VIP 採番・status PATCH・解放の動作を assert する。
// VM ブートや実際の API サーバへのアクセスは行わない。

import Foundation
import GatewayVM
import KanataCore
import Logging
import SwiftkubeModel
import Testing

// MARK: - スタブ: FakeK8sServiceClient

/// ServiceInformer が使う K8sServiceClient の最小スタブ。
/// 外から注入したイベントを1回だけ yield して終了する。
private final class FakeK8sServiceClient: K8sServiceClient, @unchecked Sendable {
    let services: [core.v1.Service]
    var resourceVersion: String

    init(services: [core.v1.Service] = [], resourceVersion: String = "1") {
        self.services = services
        self.resourceVersion = resourceVersion
    }

    func listServices() async throws -> (services: [core.v1.Service], resourceVersion: String) {
        (services, resourceVersion)
    }

    func watchServices(resourceVersion: String) async throws -> AsyncThrowingStream<ServiceClientWatchEvent, Error> {
        // watch は即終了させる (relist だけでテストする)
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }
}

// MARK: - スタブ: FakeRawRestClient

/// status PATCH の呼び出しを記録するスタブ。
/// GET は resourceVersion "42" を持つダミー JSON を返す。
/// PATCH は呼び出しを記録して 200 を返す。
final class FakeRawRestClient: RawRestClient, @unchecked Sendable {
    struct PatchCall {
        let path: String
        let body: [String: Any]
    }

    var patchCalls: [PatchCall] = []
    var patchStatusCode: Int = 200
    var getStatusCode: Int = 200

    func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
        let body = """
        {"metadata":{"resourceVersion":"42","name":"svc","namespace":"default"}}
        """.data(using: .utf8)
        return RawRestResponse(statusCode: getStatusCode, body: body)
    }

    func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }

    func post(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }

    func patch(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        let parsed = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        patchCalls.append(PatchCall(path: path, body: parsed))
        return RawRestResponse(statusCode: patchStatusCode, body: nil)
    }
}

// MARK: - ヘルパ

private func makeService(
    namespace: String = "default",
    name: String,
    uid: String,
    type: String = "ClusterIP",
    clusterIP: String = "10.96.0.1",
    loadBalancerVIPs: [String] = []
) -> core.v1.Service {
    let status: core.v1.ServiceStatus? = loadBalancerVIPs.isEmpty ? nil : core.v1.ServiceStatus(
        loadBalancer: core.v1.LoadBalancerStatus(
            ingress: loadBalancerVIPs.map { ip in core.v1.LoadBalancerIngress(ip: ip) }
        )
    )
    return core.v1.Service(
        metadata: meta.v1.ObjectMeta(
            name: name,
            namespace: namespace,
            resourceVersion: "1",
            uid: uid
        ),
        spec: core.v1.ServiceSpec(
            clusterIP: clusterIP,
            type: type
        ),
        status: status
    )
}

private func makeLogger() -> Logger {
    Logger(label: "test.service-status-reconciler")
}

// MARK: - VIPAllocator Tests

@Suite("VIPAllocator")
struct VIPAllocatorTests {

    @Test("基本採番: 最初の VIP が .200 になる")
    func firstAllocation() {
        var allocator = VIPAllocator(subnet: "192.168.100.0", start: 200, end: 250)
        let vip = allocator.allocate()
        #expect(vip == "192.168.100.200")
    }

    @Test("連続採番: 2番目は .201")
    func sequentialAllocation() {
        var allocator = VIPAllocator(subnet: "192.168.100.0", start: 200, end: 250)
        _ = allocator.allocate()
        let second = allocator.allocate()
        #expect(second == "192.168.100.201")
    }

    @Test("解放後は再採番される")
    func releaseAndReallocate() {
        var allocator = VIPAllocator(subnet: "192.168.100.0", start: 200, end: 200)
        let vip = allocator.allocate()
        #expect(vip == "192.168.100.200")

        allocator.release("192.168.100.200")
        let reallocated = allocator.allocate()
        #expect(reallocated == "192.168.100.200")
    }

    @Test("プール枯渇: nil が返る")
    func exhaustion() {
        var allocator = VIPAllocator(subnet: "192.168.100.0", start: 200, end: 200)
        _ = allocator.allocate()            // .200 採番済み
        let overflow = allocator.allocate() // 枯渇
        #expect(overflow == nil)
    }

    @Test("isAllocated が採番状態を正しく返す")
    func isAllocatedCheck() {
        var allocator = VIPAllocator(subnet: "192.168.100.0", start: 200, end: 250)
        #expect(!allocator.isAllocated("192.168.100.200"))
        _ = allocator.allocate()
        #expect(allocator.isAllocated("192.168.100.200"))
        allocator.release("192.168.100.200")
        #expect(!allocator.isAllocated("192.168.100.200"))
    }

    @Test("不正サブネットは空プールになる")
    func invalidSubnet() {
        var allocator = VIPAllocator(subnet: "invalid", start: 200, end: 250)
        #expect(allocator.allocate() == nil)
    }

    @Test("start > end は空プールになる")
    func invertedRange() {
        var allocator = VIPAllocator(subnet: "192.168.100.0", start: 250, end: 200)
        #expect(allocator.allocate() == nil)
    }
}

// MARK: - スタブ: ControlledFakeK8sServiceClient

/// list で初期サービスを返し、watch ストリームに任意のイベントを注入できるスタブ。
/// onVIPsChanged テスト用: 削除・type 変更イベントを watch 経由で送る。
private final class ControlledFakeK8sServiceClient: K8sServiceClient, @unchecked Sendable {
    let initialServices: [core.v1.Service]
    var resourceVersion: String

    // list 完了後に watch ストリームへ追加イベントを注入するためのコンティニュエーション
    var watchContinuation: AsyncThrowingStream<ServiceClientWatchEvent, Error>.Continuation?

    init(services: [core.v1.Service] = [], resourceVersion: String = "1") {
        self.initialServices = services
        self.resourceVersion = resourceVersion
    }

    func listServices() async throws -> (services: [core.v1.Service], resourceVersion: String) {
        (initialServices, resourceVersion)
    }

    func watchServices(resourceVersion: String) async throws -> AsyncThrowingStream<ServiceClientWatchEvent, Error> {
        AsyncThrowingStream { continuation in
            self.watchContinuation = continuation
            // finish しない: テストが明示的に終了させる
        }
    }

    /// watch ストリームにイベントを注入する。
    func sendWatchEvent(_ event: ServiceClientWatchEvent) {
        watchContinuation?.yield(event)
    }
}

// MARK: - スタブ: VIPCallbackRecorder

/// onVIPsChanged に渡された VIP 集合を記録するレコーダ。
private final class VIPCallbackRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [[String]] = []

    var calls: [[String]] {
        lock.withLock { _calls }
    }

    func callback(_ vips: [String]) async {
        lock.withLock { _calls.append(vips.sorted()) }
    }
}

// MARK: - ServiceStatusReconciler Tests

@Suite("ServiceStatusReconciler")
struct ServiceStatusReconcilerTests {

    /// relist で type=LoadBalancer のサービスを検知し、PATCH が飛ぶことを確認。
    @Test("type=LoadBalancer の Service に VIP を採番して PATCH する")
    func patchesLoadBalancerService() async throws {
        let svc = makeService(name: "my-lb", uid: "uid-1", type: "LoadBalancer")
        let fakeClient = FakeK8sServiceClient(services: [svc], resourceVersion: "1")
        let fakeRest   = FakeRawRestClient()
        let logger     = makeLogger()

        let reconciler = ServiceStatusReconciler(
            serviceClient: fakeClient,
            rawRestClient: fakeRest,
            subnet: "192.168.100.0",
            vipStart: 200,
            vipEnd: 250,
            logger: logger
        )

        // タイムアウト付きで run() を実行し、relist が終わったら cancel する
        let task = Task {
            await reconciler.run()
        }
        // relist 完了まで少し待つ
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()

        // PATCH が1回呼ばれていることを確認
        #expect(fakeRest.patchCalls.count == 1)
        let call = fakeRest.patchCalls[0]
        #expect(call.path == "/api/v1/namespaces/default/services/my-lb/status")

        // body に VIP が設定されていることを確認
        let status = call.body["status"] as? [String: Any]
        let lb     = status?["loadBalancer"] as? [String: Any]
        let ingress = lb?["ingress"] as? [[String: Any]]
        #expect(ingress?.first?["ip"] as? String == "192.168.100.200")
    }

    /// type=ClusterIP の Service は PATCH されない。
    @Test("type=ClusterIP の Service はスキップされる")
    func skipsClusterIPService() async throws {
        let svc = makeService(name: "my-clusterip", uid: "uid-2", type: "ClusterIP")
        let fakeClient = FakeK8sServiceClient(services: [svc], resourceVersion: "1")
        let fakeRest   = FakeRawRestClient()
        let logger     = makeLogger()

        let reconciler = ServiceStatusReconciler(
            serviceClient: fakeClient,
            rawRestClient: fakeRest,
            subnet: "192.168.100.0",
            logger: logger
        )

        let task = Task { await reconciler.run() }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()

        // PATCH が呼ばれていないことを確認
        #expect(fakeRest.patchCalls.isEmpty)
    }

    /// status 設定済みの Service は再採番しない (冪等)。
    @Test("status.loadBalancer.ingress 設定済みの Service は PATCH しない")
    func idempotentWhenStatusAlreadySet() async throws {
        let svc = makeService(
            name: "already-set",
            uid: "uid-3",
            type: "LoadBalancer",
            loadBalancerVIPs: ["192.168.100.200"]
        )
        let fakeClient = FakeK8sServiceClient(services: [svc], resourceVersion: "1")
        let fakeRest   = FakeRawRestClient()
        let logger     = makeLogger()

        let reconciler = ServiceStatusReconciler(
            serviceClient: fakeClient,
            rawRestClient: fakeRest,
            subnet: "192.168.100.0",
            logger: logger
        )

        let task = Task { await reconciler.run() }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()

        // 既に status 設定済みなので追加 PATCH は不要
        #expect(fakeRest.patchCalls.isEmpty)
    }

    /// 複数 Service に対し、それぞれ異なる VIP が採番されることを確認。
    @Test("複数 Service に対し異なる VIP が採番される")
    func multiplePatchesWithDifferentVIPs() async throws {
        let svc1 = makeService(name: "svc-1", uid: "uid-a", type: "LoadBalancer")
        let svc2 = makeService(name: "svc-2", uid: "uid-b", type: "LoadBalancer")
        let fakeClient = FakeK8sServiceClient(services: [svc1, svc2], resourceVersion: "1")
        let fakeRest   = FakeRawRestClient()
        let logger     = makeLogger()

        let reconciler = ServiceStatusReconciler(
            serviceClient: fakeClient,
            rawRestClient: fakeRest,
            subnet: "192.168.100.0",
            logger: logger
        )

        let task = Task { await reconciler.run() }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()

        #expect(fakeRest.patchCalls.count == 2)

        // 採番された VIP が2つとも異なることを確認
        let vips = fakeRest.patchCalls.compactMap { call -> String? in
            let status  = call.body["status"] as? [String: Any]
            let lb      = status?["loadBalancer"] as? [String: Any]
            let ingress = lb?["ingress"] as? [[String: Any]]
            return ingress?.first?["ip"] as? String
        }
        #expect(vips.count == 2)
        #expect(Set(vips).count == 2, "2つの VIP が重複していない")
    }

    // MARK: - onVIPsChanged 通知テスト

    /// VIP 採番後に onVIPsChanged が新 VIP を含む集合で呼ばれること。
    @Test("VIP 採番後に onVIPsChanged が新 VIP を含む集合で呼ばれる")
    func onVIPsChangedCalledAfterAllocation() async throws {
        let svc = makeService(name: "lb-svc", uid: "uid-alloc", type: "LoadBalancer")
        let fakeClient = FakeK8sServiceClient(services: [svc], resourceVersion: "1")
        let fakeRest   = FakeRawRestClient()
        let recorder   = VIPCallbackRecorder()
        let logger     = makeLogger()

        let reconciler = ServiceStatusReconciler(
            serviceClient: fakeClient,
            rawRestClient: fakeRest,
            subnet: "192.168.100.0",
            vipStart: 200,
            vipEnd: 250,
            onVIPsChanged: { vips in await recorder.callback(vips) },
            logger: logger
        )

        let task = Task { await reconciler.run() }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()

        // 採番後に少なくとも1回コールバックが呼ばれ、新 VIP が含まれていること
        #expect(!recorder.calls.isEmpty, "onVIPsChanged が呼ばれていない")
        let lastCall = recorder.calls.last ?? []
        #expect(lastCall.contains("192.168.100.200"), "採番した VIP がコールバックに含まれていない")
    }

    /// Service 削除後に onVIPsChanged が縮んだ VIP 集合(空)で呼ばれること。
    @Test("Service 削除後に onVIPsChanged が解放後の VIP 集合で呼ばれる")
    func onVIPsChangedCalledAfterDeletion() async throws {
        let svc = makeService(name: "lb-del", uid: "uid-del", type: "LoadBalancer")
        let fakeClient = ControlledFakeK8sServiceClient(services: [svc], resourceVersion: "1")
        let fakeRest   = FakeRawRestClient()
        let recorder   = VIPCallbackRecorder()
        let logger     = makeLogger()

        let reconciler = ServiceStatusReconciler(
            serviceClient: fakeClient,
            rawRestClient: fakeRest,
            subnet: "192.168.100.0",
            vipStart: 200,
            vipEnd: 250,
            onVIPsChanged: { vips in await recorder.callback(vips) },
            logger: logger
        )

        let task = Task { await reconciler.run() }

        // relist + PATCH 完了まで待つ
        try await Task.sleep(for: .milliseconds(300))

        // watch 経由で削除イベントを送る
        fakeClient.sendWatchEvent(.deleted(svc))

        // 削除通知の処理完了まで待つ
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()

        // 採番コールバック + 削除コールバックの2回以上呼ばれていること
        #expect(recorder.calls.count >= 2, "削除後のコールバックが呼ばれていない (呼ばれた回数: \(recorder.calls.count))")
        // 最後のコールバックは VIP が空のはず (唯一の Service が削除された)
        let lastCall = recorder.calls.last ?? []
        #expect(lastCall.isEmpty, "削除後の VIP 集合が空でない: \(lastCall)")
    }

    /// LoadBalancer → 非 LoadBalancer 変更で VIP が解放され onVIPsChanged が呼ばれること。
    @Test("LoadBalancer から ClusterIP へ変更すると onVIPsChanged が解放後の VIP 集合で呼ばれる")
    func onVIPsChangedCalledAfterTypeChange() async throws {
        let lbSvc = makeService(name: "lb-type", uid: "uid-type", type: "LoadBalancer")
        let fakeClient = ControlledFakeK8sServiceClient(services: [lbSvc], resourceVersion: "1")
        let fakeRest   = FakeRawRestClient()
        let recorder   = VIPCallbackRecorder()
        let logger     = makeLogger()

        let reconciler = ServiceStatusReconciler(
            serviceClient: fakeClient,
            rawRestClient: fakeRest,
            subnet: "192.168.100.0",
            vipStart: 200,
            vipEnd: 250,
            onVIPsChanged: { vips in await recorder.callback(vips) },
            logger: logger
        )

        let task = Task { await reconciler.run() }

        // relist + PATCH 完了まで待つ
        try await Task.sleep(for: .milliseconds(300))

        // watch 経由で type=ClusterIP に変わった modified イベントを送る
        let clusterIPSvc = makeService(name: "lb-type", uid: "uid-type", type: "ClusterIP")
        fakeClient.sendWatchEvent(.modified(clusterIPSvc))

        try await Task.sleep(for: .milliseconds(200))
        task.cancel()

        // type 変更後のコールバックで VIP が空のはず
        #expect(recorder.calls.count >= 2, "type 変更後のコールバックが呼ばれていない (呼ばれた回数: \(recorder.calls.count))")
        let lastCall = recorder.calls.last ?? []
        #expect(lastCall.isEmpty, "type 変更後の VIP 集合が空でない: \(lastCall)")
    }

    /// PATCH 409 リトライ上限超過で VIP がプールに返り、次の採番で再利用されること。
    @Test("PATCH 409 リトライ上限超過で VIP がプールへ返る")
    func vipReturnedToPoolOnPatchRetryExhausted() async throws {
        // maxRetries(5) 回以上 409 を返すスタブ
        let fakeRest   = FakeRawRestClient()
        fakeRest.patchStatusCode = 409

        let svc = makeService(name: "retry-svc", uid: "uid-retry", type: "LoadBalancer")
        let fakeClient = FakeK8sServiceClient(services: [svc], resourceVersion: "1")
        let recorder   = VIPCallbackRecorder()
        let logger     = makeLogger()

        let reconciler = ServiceStatusReconciler(
            serviceClient: fakeClient,
            rawRestClient: fakeRest,
            subnet: "192.168.100.0",
            vipStart: 200,
            vipEnd: 200, // プールに1つしかない
            onVIPsChanged: { vips in await recorder.callback(vips) },
            logger: logger
        )

        let task = Task { await reconciler.run() }
        // maxRetries(5) 回 GET+PATCH する時間を確保する
        try await Task.sleep(for: .milliseconds(500))
        task.cancel()

        // リトライ上限超過後に onVIPsChanged が呼ばれ、VIP が空(解放済み)のはず
        #expect(!recorder.calls.isEmpty, "onVIPsChanged が1度も呼ばれていない")
        let lastCall = recorder.calls.last ?? []
        #expect(lastCall.isEmpty, "リトライ超過後も VIP が解放されていない: \(lastCall)")
    }
}
