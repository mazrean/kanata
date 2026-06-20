// ControlPlaneHealthClientTests — ControlPlaneHealthClient ユニットテスト
//
// 対象:
//   - ControlPlaneHealthClient.probeReadyz() / probeLivez()
//     * 200 → .ok
//     * 非200 → .notReady(statusCode:)
//     * 例外スロー → .unreachable(reason:)
//   - ControlPlaneHealthClient.listPods(namespace:) のデコード
//     * Running+Ready Pod → isReady == true
//     * Pending Pod → isReady == false
//     * コンポーネント欠損 (items が空) → [] を返す
//     * 非2xx → ControlPlaneHealthError.podListFailed
//     * 本文が nil → [] を返す
//
// テストフレームワーク: Swift Testing (import Testing, @Suite/@Test/#expect)
// スタイル: Tests/KanataCoreTests/RawRestClientTests.swift に準拠

import Foundation
import Logging
import Testing

@testable import KanataCore

// MARK: - ScriptedRawRestClient

/// 連続した呼び出しに対して順番にプリセットしたレスポンスを返す RawRestClient。
/// responses が尽きたら最後のレスポンスを繰り返す。
final class ScriptedRawRestClient: RawRestClient, @unchecked Sendable {
    /// 各呼び出しに対する結果 (レスポンスまたはエラー)。
    enum Outcome: Sendable {
        case response(RawRestResponse)
        case failure(any Error)
    }

    private let lock = NSLock()
    private var outcomes: [Outcome]

    init(outcomes: [Outcome]) {
        self.outcomes = outcomes
    }

    /// 便利イニシャライザ: 固定レスポンスを返す。
    convenience init(fixed: RawRestResponse) {
        self.init(outcomes: [.response(fixed)])
    }

    /// 便利イニシャライザ: 常にエラーをスローする。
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
        case .response(let r): return r
        case .failure(let e): throw e
        }
    }

    func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        switch next() {
        case .response(let r): return r
        case .failure(let e): throw e
        }
    }

    func post(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        switch next() {
        case .response(let r): return r
        case .failure(let e): throw e
        }
    }

    func patch(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        switch next() {
        case .response(let r): return r
        case .failure(let e): throw e
        }
    }
}

// MARK: - HealthProbeResult テスト

@Suite("ControlPlaneHealthClient.probe")
struct ControlPlaneHealthClientProbeTests {
    private let logger = Logger(label: "test.health.probe")

    // MARK: probeReadyz

    @Test("probeReadyz: 200 → .ok")
    func probeReadyzOk() async {
        let client = ScriptedRawRestClient(fixed: RawRestResponse(statusCode: 200, body: nil))
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let result = await healthClient.probeReadyz()

        #expect(result == .ok, "200 は .ok であること")
        #expect(result.isReady, "isReady が true であること")
    }

    @Test("probeReadyz: 503 → .notReady(statusCode: 503)")
    func probeReadyzNotReady() async {
        let client = ScriptedRawRestClient(fixed: RawRestResponse(statusCode: 503, body: nil))
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let result = await healthClient.probeReadyz()

        if case .notReady(let code) = result {
            #expect(code == 503, "statusCode が 503 であること")
        } else {
            Issue.record("期待値: .notReady(503)、実際: \(result)")
        }
        #expect(!result.isReady, "isReady が false であること")
    }

    @Test("probeReadyz: 例外スロー → .unreachable")
    func probeReadyzUnreachable() async {
        struct ConnRefused: Error {}
        let client = ScriptedRawRestClient(error: ConnRefused())
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let result = await healthClient.probeReadyz()

        if case .unreachable = result {
            // expected
        } else {
            Issue.record("期待値: .unreachable、実際: \(result)")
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
            Issue.record("期待値: .notReady(500)、実際: \(result)")
        }
    }

    @Test("probeLivez: TLS エラー相当の例外 → .unreachable")
    func probeLivezTLSError() async {
        struct TLSError: Error {}
        let client = ScriptedRawRestClient(error: TLSError())
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let result = await healthClient.probeLivez()

        if case .unreachable(let reason) = result {
            // reason には何らかの文字列が入る
            #expect(!reason.isEmpty, "unreachable.reason が空でないこと")
        } else {
            Issue.record("期待値: .unreachable、実際: \(result)")
        }
    }
}

// MARK: - listPods テスト

@Suite("ControlPlaneHealthClient.listPods")
struct ControlPlaneHealthClientListPodsTests {
    private let logger = Logger(label: "test.health.pods")

    // MARK: フィクスチャ

    /// Running + Ready な CP コンポーネント Pod 2 個を含む kube-system pods レスポンス。
    private static let runningReadyPodsJSON = """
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
    """.data(using: .utf8)!

    /// Pending Pod を含む (未スケジュール / コンテナ未起動) レスポンス。
    private static let pendingPodJSON = """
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
    """.data(using: .utf8)!

    /// Pod がないレスポンス (items 空配列)。
    private static let emptyPodsJSON = """
    {
        "apiVersion": "v1",
        "kind": "PodList",
        "items": []
    }
    """.data(using: .utf8)!

    /// コンテナが複数あり一部未 Ready なレスポンス。
    private static let partiallyReadyJSON = """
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
    """.data(using: .utf8)!

    // MARK: テスト

    @Test("Running+Ready Pod → isReady == true")
    func runningReadyPodsAreReady() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: Self.runningReadyPodsJSON)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let pods = try await healthClient.listPods(namespace: "kube-system")

        #expect(pods.count == 2, "Pod が 2 個返ること")
        for pod in pods {
            #expect(pod.isReady, "\(pod.name) が Ready であること")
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
        #expect(!pod.isReady, "Pending Pod は Ready でないこと")
    }

    @Test("items が空 → 空配列を返す")
    func emptyItemsReturnsEmpty() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: Self.emptyPodsJSON)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let pods = try await healthClient.listPods(namespace: "kube-system")

        #expect(pods.isEmpty, "空の items に対して空配列を返すこと")
    }

    @Test("body が nil → 空配列を返す")
    func nilBodyReturnsEmpty() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: nil)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let pods = try await healthClient.listPods(namespace: "kube-system")

        #expect(pods.isEmpty, "nil body に対して空配列を返すこと")
    }

    @Test("コンテナが一部 Ready でない → isReady == false")
    func partialContainerReadiness() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: Self.partiallyReadyJSON)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let pods = try await healthClient.listPods(namespace: "kube-system")

        #expect(pods.count == 1)
        let pod = try #require(pods.first)
        #expect(!pod.allContainersReady, "一部 Ready でないコンテナがある Pod は allContainersReady == false")
        #expect(!pod.isReady)
    }

    @Test("503 レスポンス → ControlPlaneHealthError.podListFailed をスロー")
    func nonOKStatusThrows() async {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 503, body: "Service Unavailable".data(using: .utf8))
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        await #expect(throws: ControlPlaneHealthError.self) {
            _ = try await healthClient.listPods(namespace: "kube-system")
        }
    }

    @Test("404 レスポンス → ControlPlaneHealthError.podListFailed(statusCode: 404) をスロー")
    func notFoundStatusThrows() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 404, body: nil)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        do {
            _ = try await healthClient.listPods(namespace: "kube-system")
            Issue.record("エラーがスローされるべき")
        } catch let err as ControlPlaneHealthError {
            if case .podListFailed(let code, _) = err {
                #expect(code == 404)
            } else {
                Issue.record("想定外の ControlPlaneHealthError: \(err)")
            }
        } catch {
            Issue.record("想定外のエラー型: \(error)")
        }
    }

    @Test("annotations が mirror アノテーションを持つ Pod → annotations に反映される")
    func podAnnotationsPreserved() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: Self.runningReadyPodsJSON)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let pods = try await healthClient.listPods(namespace: "kube-system")

        let apiserver = try #require(pods.first { $0.name.hasPrefix("kube-apiserver") })
        #expect(apiserver.annotations["kubernetes.io/config.mirror"] != nil,
                "mirror アノテーションが保持されること")
    }

    @Test("annotations がない Pod → annotations は空辞書")
    func podWithoutAnnotationsHasEmptyDict() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: Self.pendingPodJSON)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let pods = try await healthClient.listPods(namespace: "kube-system")

        let pod = try #require(pods.first)
        #expect(pod.annotations.isEmpty, "アノテーションなしの Pod は空辞書")
    }
}

// MARK: - getPod テスト

@Suite("ControlPlaneHealthClient.getPod")
struct ControlPlaneHealthClientGetPodTests {
    private let logger = Logger(label: "test.health.getpod")

    /// Running+Ready な単一 pod JSON。
    private static let readyPodJSON = """
    {
        "metadata": {"name": "etcd-kanata-test", "namespace": "kube-system"},
        "status": {
            "phase": "Running",
            "conditions": [{"type": "Ready", "status": "True"}],
            "containerStatuses": [{"ready": true}]
        }
    }
    """.data(using: .utf8)!

    /// Pending な単一 pod JSON。
    private static let pendingPodJSON = """
    {
        "metadata": {"name": "kube-scheduler-kanata-test", "namespace": "kube-system"},
        "status": {
            "phase": "Pending"
        }
    }
    """.data(using: .utf8)!

    @Test("2xx + Ready な単一 pod → PodReadinessInfo(isReady=true) を返す")
    func twoXXReadyPodReturnsInfo() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: Self.readyPodJSON)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let info = try await healthClient.getPod(name: "etcd-kanata-test", namespace: "kube-system")

        let pod = try #require(info, "2xx+Ready pod は nil でないこと")
        #expect(pod.name == "etcd-kanata-test")
        #expect(pod.isReady, "Running+Ready pod は isReady=true であること")
    }

    @Test("2xx + Pending な単一 pod → PodReadinessInfo(isReady=false) を返す")
    func twoXXPendingPodReturnsInfo() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: Self.pendingPodJSON)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let info = try await healthClient.getPod(name: "kube-scheduler-kanata-test", namespace: "kube-system")

        let pod = try #require(info, "2xx+Pending pod は nil でないこと")
        #expect(pod.phase == "Pending")
        #expect(!pod.isReady, "Pending pod は isReady=false であること")
    }

    @Test("404 → nil を返す (throw しない)")
    func notFoundReturnsNil() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 404, body: nil)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let info = try await healthClient.getPod(name: "no-such-pod", namespace: "kube-system")

        #expect(info == nil, "404 は nil を返すこと (throw しないこと)")
    }

    @Test("503 → ControlPlaneHealthError.getPodFailed をスロー")
    func serverErrorThrows() async {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 503, body: "Service Unavailable".data(using: .utf8))
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        await #expect(throws: ControlPlaneHealthError.self) {
            _ = try await healthClient.getPod(name: "etcd-kanata-test", namespace: "kube-system")
        }
    }

    @Test("503 → getPodFailed のステータスコードが 503")
    func serverErrorHasCorrectStatusCode() async {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 503, body: nil)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        do {
            _ = try await healthClient.getPod(name: "etcd-kanata-test", namespace: "kube-system")
            Issue.record("エラーがスローされるべき")
        } catch let err as ControlPlaneHealthError {
            if case .getPodFailed(let code, _) = err {
                #expect(code == 503, "getPodFailed のステータスコードが 503 であること")
            } else {
                Issue.record("想定外の ControlPlaneHealthError: \(err)")
            }
        } catch {
            Issue.record("想定外のエラー型: \(error)")
        }
    }

    @Test("2xx だが body が nil → nil を返す")
    func twoXXNilBodyReturnsNil() async throws {
        let client = ScriptedRawRestClient(
            fixed: RawRestResponse(statusCode: 200, body: nil)
        )
        let healthClient = ControlPlaneHealthClient(client: client, logger: logger)

        let info = try await healthClient.getPod(name: "etcd-kanata-test", namespace: "kube-system")

        #expect(info == nil, "2xx だが body なしは nil を返すこと")
    }

    @Test("transport エラー → throw が呼び出し元に伝播する")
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
        #expect(threw, "transport エラーは throw で伝播すること")
    }
}

// MARK: - PodReadinessInfo ユニットテスト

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

    @Test("phase が Pending → isReady false")
    func notReadyWhenPending() {
        let pod = PodReadinessInfo(
            name: "kube-scheduler-node",
            phase: "Pending",
            readyConditionStatus: nil,
            allContainersReady: false
        )
        #expect(!pod.isReady)
    }

    @Test("readyConditionStatus が False → isReady false")
    func notReadyWhenConditionFalse() {
        let pod = PodReadinessInfo(
            name: "coredns-node",
            phase: "Running",
            readyConditionStatus: "False",
            allContainersReady: true
        )
        #expect(!pod.isReady)
    }

    @Test("allContainersReady が false → isReady false")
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

// MARK: - HealthProbeResult ユニットテスト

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
