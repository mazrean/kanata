// ControlPlaneReadinessTests — ControlPlaneReadiness ユニットテスト
//
// 対象:
//   - Phase A (apiserver /readyz) ポーリング
//     * unreachable → reachable-not-ready → ready のフェーズ遷移
//     * タイムアウト → success=false、全コンポーネント notReady
//   - Phase B (mirror pod Ready 待機)
//     * コンポーネントが 1 つずつ Ready になるシナリオ
//     * 全 5 コンポーネントが揃ったら success=true
//     * タイムアウト → success=false、未 Ready コンポーネント一覧
//   - onProgress コールバックが期待する順序で呼ばれること
//
// テストフレームワーク: Swift Testing (import Testing, @Suite/@Test/#expect)
// スタイル: Tests/PodControllerTests/ProbeRunnerTests.swift に準拠
//
// 注意: Task.sleep に依存する実装のためタイムアウトは短く (< 2s) 設定し、
//       テスト全体が 30s 以内に完了するようにする。

import Foundation
import Logging
import Testing

@testable import KanataCore

// MARK: - ScriptedHealthClient

/// 各 get(path:) 呼び出しに対してプリセットした応答シーケンスを返すクライアント。
///
/// responses が尽きたら末尾要素を繰り返す。
/// スレッドセーフ: NSLock で保護。
final class ScriptedHealthClient: RawRestClient, @unchecked Sendable {
    enum Response: Sendable {
        /// 正常な HTTP レスポンス。
        case http(statusCode: Int, body: Data?)
        /// 例外をスロー (接続拒否 / TLS エラーなどをシミュレート)。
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

/// パスによって応答を切り替えるクライアント。
///
/// /readyz および /livez は ScriptedHealthClient 同様のシーケンス応答。
/// /api/v1/namespaces/kube-system/pods/<name> は podResponders テーブルで解決。
/// podResponders に登録されていないパスは 404 を返す。
/// スレッドセーフ: NSLock で保護。
final class PathRoutedHealthClient: RawRestClient, @unchecked Sendable {
    enum Response: Sendable {
        case http(statusCode: Int, body: Data?)
        case error(String)
    }

    /// /readyz・/livez 用シーケンス応答。
    private let lock = NSLock()
    private var healthResponses: [Response]

    /// pod 名 → シーケンス応答。呼び出しごとに先頭を消費し末尾を繰り返す。
    private var podResponders: [String: [Response]]

    /// listPods (/api/v1/namespaces/kube-system/pods) 用シーケンス応答。
    /// nil の場合は常に error をスロー(大 LIST 失敗シミュレーション)。
    private var listPodsResponses: [Response]?

    /// /serviceaccounts/ GET 用シーケンス応答(Phase C)。
    /// デフォルトは常に 200(default SA は既存)で、既存の happy-path テストを通す。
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
        let r: Response
        if seq.count == 1 {
            r = seq[0]
        } else {
            r = seq.removeFirst()
            podResponders[name] = seq
        }
        return r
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
        let r: Response
        if seq.count == 1 {
            r = seq[0]
        } else {
            r = seq.removeFirst()
            listPodsResponses = seq
        }
        return r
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

    /// 単一 pod が Running+Ready な JSON。
    static func readyPodJSON(name: String) -> Data {
        """
        {
            "metadata": {"name": "\(name)", "namespace": "kube-system"},
            "status": {
                "phase": "Running",
                "conditions": [{"type": "Ready", "status": "True"}],
                "containerStatuses": [{"ready": true}]
            }
        }
        """.data(using: .utf8)!
    }

    /// 単一 pod が Pending な JSON。
    static func pendingPodJSON(name: String) -> Data {
        """
        {
            "metadata": {"name": "\(name)", "namespace": "kube-system"},
            "status": {
                "phase": "Pending"
            }
        }
        """.data(using: .utf8)!
    }

    /// per-pod GET が全コンポーネント Ready を返す podResponders テーブルを生成。
    static func allReadyResponders(nodeName: String) -> [String: [PathRoutedHealthClient.Response]] {
        var table: [String: [PathRoutedHealthClient.Response]] = [:]
        for component in ControlPlaneComponent.allCases {
            let name = "\(component.staticPodName)-\(nodeName)"
            table[name] = [.http(statusCode: 200, body: readyPodJSON(name: name))]
        }
        return table
    }

    /// 指定コンポーネントだけ Ready、残りは Pending の podResponders テーブル。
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

// MARK: - ControlPlaneReadiness テスト

@Suite("ControlPlaneReadiness")
struct ControlPlaneReadinessTests {

    private let logger = Logger(label: "test.cp-readiness")
    private let nodeName = "kanata-test"

    // MARK: - Phase A: apiserver 待機

    @Test("Phase A: unreachable → notReady → ready のフェーズ遷移")
    func phaseATransitions() async {
        // Phase A: 3回でok。Phase B: 全コンポーネント即 Ready。
        let client = PathRoutedHealthClient(
            healthResponses: [
                .error("connection refused"),           // /readyz 1回目
                .http(statusCode: 503, body: nil),      // /readyz 2回目
                .http(statusCode: 200, body: nil),      // /readyz 3回目 → Phase A 完了
            ],
            podResponders: PodFixtures.allReadyResponders(nodeName: nodeName)
        )

        nonisolated(unsafe) var progressEvents: [ReadinessProgress] = []
        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .seconds(5),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        let result = await waiter.wait { event in
            progressEvents.append(event)
        }

        #expect(result.success, "全コンポーネントが Ready になり success=true であること")

        // apiserverWaiting が少なくとも 3 回呼ばれた
        let waitingEvents = progressEvents.compactMap {
            if case .apiserverWaiting(let a) = $0 { return a } else { return nil }
        }
        #expect(waitingEvents.count >= 3, "apiserverWaiting が 3 回以上呼ばれること")

        // apiserverReady が呼ばれた
        let hasApiserverReady = progressEvents.contains {
            if case .apiserverReady = $0 { return true } else { return false }
        }
        #expect(hasApiserverReady, "apiserverReady イベントが発生すること")
    }

    @Test("Phase A タイムアウト: apiserver が一度も応答しない → success=false")
    func phaseATimeout() async {
        // 常に接続拒否
        let client = ScriptedHealthClient([.error("connection refused")])
        nonisolated(unsafe) var progressEvents: [ReadinessProgress] = []

        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .milliseconds(100),   // 100ms で即タイムアウト
            pollInterval: .milliseconds(10),
            logger: logger
        )

        let result = await waiter.wait { event in
            progressEvents.append(event)
        }

        #expect(!result.success, "タイムアウト時は success=false")
        #expect(result.notReady.count == ControlPlaneComponent.allCases.count,
                "タイムアウト時は全コンポーネントが notReady")

        // apiserverReady は呼ばれない
        let hasApiserverReady = progressEvents.contains {
            if case .apiserverReady = $0 { return true } else { return false }
        }
        #expect(!hasApiserverReady, "タイムアウト時 apiserverReady は呼ばれない")
    }

    // MARK: - Phase B: コンポーネント Ready 待機

    @Test("Phase B: コンポーネントが 1 つずつ Ready になる")
    func phaseBComponentsAppearOneByOne() async {
        // Phase A: 即成功
        // Phase B:
        //   1回目: etcd のみ Ready、残りは Pending
        //   2回目: etcd は latch 済みでスキップ。apiserver が Ready に。残りは Pending。
        //   3回目以降: 全コンポーネント Ready に。
        //
        // 各 pod の応答シーケンスを設定する。
        let nodeName = nodeName
        var podResponders: [String: [PathRoutedHealthClient.Response]] = [:]

        // etcd: 1回目から Ready
        let etcdName = "etcd-\(nodeName)"
        podResponders[etcdName] = [.http(statusCode: 200, body: PodFixtures.readyPodJSON(name: etcdName))]

        // kube-apiserver: 1回目 Pending → 2回目以降 Ready
        let apiName = "kube-apiserver-\(nodeName)"
        podResponders[apiName] = [
            .http(statusCode: 200, body: PodFixtures.pendingPodJSON(name: apiName)),
            .http(statusCode: 200, body: PodFixtures.readyPodJSON(name: apiName)),
        ]

        // 残りのコンポーネント: 1回目・2回目 Pending → 3回目以降 Ready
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
            timeout: .seconds(5),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        let result = await waiter.wait { event in
            progressEvents.append(event)
            if case .componentReady(let c) = event {
                componentReadyEvents.append(c)
            }
        }

        #expect(result.success, "全コンポーネントが Ready になり success=true")
        #expect(componentReadyEvents.count == ControlPlaneComponent.allCases.count,
                "componentReady が 5 回呼ばれること")

        // etcd が最初に Ready になっているはず
        #expect(componentReadyEvents.first == .etcd, "etcd が最初に Ready になること")

        // 各コンポーネントの componentReady は 1 回ずつ
        for component in ControlPlaneComponent.allCases {
            let count = componentReadyEvents.filter { $0 == component }.count
            #expect(count == 1, "\(component) の componentReady は 1 回だけ呼ばれること")
        }
    }

    @Test("Phase B タイムアウト: 一部コンポーネントが Ready にならない → structured result")
    func phaseBTimeout() async {
        // Phase A: 即成功、Phase B: etcd のみ Ready のまま永続。他は Pending。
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
            if case .componentReady(let c) = event {
                componentReadyEvents.append(c)
            }
        }

        #expect(!result.success, "タイムアウト時は success=false")

        // notReady に etcd 以外が含まれる
        let notReadyComponents = Set(result.notReady)
        #expect(!notReadyComponents.contains(.etcd), "etcd は Ready なので notReady に含まれない")
        #expect(notReadyComponents.contains(.kubeApiserver))
        #expect(notReadyComponents.contains(.kubeControllerManager))
        #expect(notReadyComponents.contains(.kubeScheduler))
        #expect(notReadyComponents.contains(.coredns))

        // components の count は全コンポーネント数
        #expect(result.components.count == ControlPlaneComponent.allCases.count)
    }

    @Test("Phase B: 全コンポーネントが最初から Ready → 即 success=true")
    func phaseBAllReadyImmediately() async {
        let client = PathRoutedHealthClient(
            healthResponses: [.http(statusCode: 200, body: nil)],
            podResponders: PodFixtures.allReadyResponders(nodeName: nodeName)
        )

        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .seconds(5),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        let result = await waiter.wait { _ in }

        #expect(result.success)
        #expect(result.notReady.isEmpty, "全コンポーネントが Ready なので notReady は空")
    }

    // MARK: - progress コールバックの順序

    @Test("progress コールバックが apiserverWaiting → apiserverReady → componentReady の順で呼ばれる")
    func progressCallbackOrder() async {
        let client = PathRoutedHealthClient(
            healthResponses: [
                .error("not yet"),                   // /readyz 1回目 → unreachable
                .http(statusCode: 200, body: nil),   // /readyz 2回目 → Phase A 完了
            ],
            podResponders: PodFixtures.allReadyResponders(nodeName: nodeName)
        )

        nonisolated(unsafe) var events: [ReadinessProgress] = []

        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .seconds(5),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        _ = await waiter.wait { event in
            events.append(event)
        }

        // 最初のイベントは apiserverWaiting
        if let first = events.first {
            if case .apiserverWaiting = first {
                // ok
            } else {
                Issue.record("最初のイベントは apiserverWaiting であること。実際: \(first)")
            }
        } else {
            Issue.record("progress イベントが 1 つも呼ばれなかった")
        }

        // apiserverReady は apiserverWaiting の後
        let apiserverReadyIdx = events.firstIndex {
            if case .apiserverReady = $0 { return true } else { return false }
        }
        let lastWaitingIdx = events.indices.filter {
            if case .apiserverWaiting = events[$0] { return true } else { return false }
        }.last

        if let waitingIdx = lastWaitingIdx, let readyIdx = apiserverReadyIdx {
            #expect(waitingIdx < readyIdx,
                    "apiserverWaiting は apiserverReady の前に来ること")
        }

        // componentReady は apiserverReady の後
        let firstComponentReadyIdx = events.firstIndex {
            if case .componentReady = $0 { return true } else { return false }
        }
        if let readyIdx = apiserverReadyIdx, let componentIdx = firstComponentReadyIdx {
            #expect(readyIdx < componentIdx,
                    "apiserverReady は componentReady の前に来ること")
        }
    }

    @Test("progress: apiserverWaiting の attempt は 1 起算で単調増加する")
    func progressAttemptMonotonicallyIncreasing() async {
        // 3 回失敗してから成功
        let client = PathRoutedHealthClient(
            healthResponses: [
                .error("refused"),
                .http(statusCode: 503, body: nil),
                .error("refused again"),
                .http(statusCode: 200, body: nil),   // Phase A 完了
            ],
            podResponders: PodFixtures.allReadyResponders(nodeName: nodeName)
        )

        nonisolated(unsafe) var attempts: [Int] = []

        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .seconds(5),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        _ = await waiter.wait { event in
            if case .apiserverWaiting(let a) = event {
                attempts.append(a)
            }
        }

        #expect(attempts.count >= 3, "少なくとも 3 回 apiserverWaiting が呼ばれること")
        // 1 起算で連続
        #expect(attempts.first == 1, "attempt は 1 から始まること")
        for i in 1..<attempts.count {
            #expect(attempts[i] == attempts[i - 1] + 1,
                    "attempt は単調増加: \(attempts[i-1]) → \(attempts[i])")
        }
    }

    // MARK: - ReadinessResult の補助プロパティ

    @Test("ReadinessResult.notReady: 未 Ready コンポーネントが返る")
    func readinessResultNotReadyProp() {
        let statuses = ControlPlaneComponent.allCases.map { c in
            ComponentStatus(
                component: c,
                isReady: c == .etcd,  // etcd だけ Ready
                podName: "\(c.rawValue)-node"
            )
        }
        let result = ReadinessResult(success: false, components: statuses, elapsed: .seconds(1))

        #expect(result.notReady.count == ControlPlaneComponent.allCases.count - 1,
                "etcd 以外が notReady に含まれること")
        #expect(!result.notReady.contains(.etcd), "etcd は notReady に含まれない")
        #expect(result.notReady.contains(.kubeApiserver))
        #expect(result.notReady.contains(.kubeControllerManager))
        #expect(result.notReady.contains(.kubeScheduler))
        #expect(result.notReady.contains(.coredns))
    }

    @Test("ReadinessResult: success=true のとき notReady は空")
    func readinessResultSuccessNotReadyEmpty() {
        let statuses = ControlPlaneComponent.allCases.map { c in
            ComponentStatus(component: c, isReady: true, podName: "\(c.rawValue)-node")
        }
        let result = ReadinessResult(success: true, components: statuses, elapsed: .seconds(5))

        #expect(result.success)
        #expect(result.notReady.isEmpty)
    }

    // MARK: - Phase B: per-pod GET エラー (transient) は継続として扱う

    @Test("Phase B: per-pod GET が一時的に失敗しても待ち続ける")
    func phaseBGetPodTransientError() async {
        // Phase A: 即成功
        // 各 pod: 1回目はエラー → 2回目以降は Ready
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
            timeout: .seconds(5),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        let result = await waiter.wait { _ in }

        #expect(result.success, "一時的な getPod エラーがあっても最終的に成功すること")
    }

    // MARK: - 回帰防止: 大 listPods が常に失敗しても小 getPod で全コンポーネント確定

    @Test("大 listPods が常に失敗しても小 getPod が成功すれば全コンポーネント確定して success になる")
    func largeListFailsButSmallGetSucceeds() async {
        // 実機で直したかった核心の回帰防止テスト。
        // listPodsResponses = nil → 全 listPods 呼び出しが error をスローする設定。
        // per-pod GET は全コンポーネント Ready を返す。
        // → waitForComponents が success=true を返せることを確認する。
        let client = PathRoutedHealthClient(
            healthResponses: [.http(statusCode: 200, body: nil)],   // Phase A: 即成功
            podResponders: PodFixtures.allReadyResponders(nodeName: nodeName),
            listPodsResponses: nil  // listPods は常に失敗
        )

        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .seconds(5),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        let result = await waiter.wait { _ in }

        #expect(result.success,
                "大 listPods が常に失敗しても、小 getPod が成功すれば success=true になること")
        #expect(result.notReady.isEmpty, "全コンポーネントが Ready なので notReady は空")
    }

    // MARK: - Phase C: default ServiceAccount 待機

    @Test("Phase C: SA が遅れて作成される(404→404→200)→ success=true")
    func phaseCServiceAccountDelayed() async {
        // Phase A/B 即成功。default SA は 2 回 404 のあと 200 になる。
        let client = PathRoutedHealthClient(
            healthResponses: [.http(statusCode: 200, body: nil)],
            podResponders: PodFixtures.allReadyResponders(nodeName: nodeName),
            serviceAccountResponses: [
                .http(statusCode: 404, body: nil),   // 1回目: まだ未作成
                .http(statusCode: 404, body: nil),   // 2回目: まだ未作成
                .http(statusCode: 200, body: nil),   // 3回目: 作成された
            ]
        )

        nonisolated(unsafe) var events: [ReadinessProgress] = []
        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .seconds(5),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        let result = await waiter.wait { events.append($0) }

        #expect(result.success, "SA が最終的に作成されれば success=true")

        // serviceAccountWaiting が componentReady の後に来ること
        let firstSAWaitIdx = events.firstIndex {
            if case .serviceAccountWaiting = $0 { return true } else { return false }
        }
        let lastComponentIdx = events.indices.last {
            if case .componentReady = events[$0] { return true } else { return false }
        }
        if let saIdx = firstSAWaitIdx, let compIdx = lastComponentIdx {
            #expect(compIdx < saIdx, "serviceAccountWaiting は componentReady の後に来ること")
        } else {
            Issue.record("serviceAccountWaiting / componentReady イベントが揃わなかった")
        }

        // defaultServiceAccountReady が最後に発火すること
        let hasSAReady = events.contains {
            if case .defaultServiceAccountReady = $0 { return true } else { return false }
        }
        #expect(hasSAReady, "defaultServiceAccountReady イベントが発火すること")
    }

    @Test("Phase C タイムアウト: SA が作成されない → success=false(CP は Ready)")
    func phaseCServiceAccountTimeout() async {
        // Phase A/B 即成功だが default SA は永遠に 404。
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

        #expect(!result.success, "SA が作成されなければ success=false")
        // CP コンポーネント自体は Ready だったので notReady は空のまま
        #expect(result.notReady.isEmpty, "Phase B は通過しているので CP コンポーネントは全 Ready")
    }
}

// MARK: - ControlPlaneComponent テスト

@Suite("ControlPlaneComponent")
struct ControlPlaneComponentTests {

    @Test("allCases が 5 コンポーネントを含む")
    func allCasesCount() {
        #expect(ControlPlaneComponent.allCases.count == 5)
    }

    @Test("staticPodName が rawValue と一致する")
    func staticPodName() {
        for component in ControlPlaneComponent.allCases {
            #expect(component.staticPodName == component.rawValue)
        }
    }

    @Test("description が rawValue と一致する")
    func description() {
        for component in ControlPlaneComponent.allCases {
            #expect(component.description == component.rawValue)
        }
    }

    @Test("mirror pod 名が <component>-<nodeName> の形式")
    func mirrorPodName() {
        let nodeName = "my-node"
        for component in ControlPlaneComponent.allCases {
            let expected = "\(component.rawValue)-\(nodeName)"
            let actual   = "\(component.staticPodName)-\(nodeName)"
            #expect(actual == expected)
        }
    }
}
