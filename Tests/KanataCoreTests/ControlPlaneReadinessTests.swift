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

// MARK: - Fixtures (kube-system pods JSON)

private enum PodFixtures {

    /// kube-system の全 5 コンポーネントが Running+Ready な pods レスポンス。
    static func allReady(nodeName: String) -> Data {
        let components = ControlPlaneComponent.allCases
        let items = components.map { c in readyPodJSON(name: "\(c.staticPodName)-\(nodeName)") }
        return podListJSON(items: items)
    }

    /// 指定コンポーネントのみが Ready で残りは Pending な pods レスポンス。
    static func onlyReady(_ ready: Set<ControlPlaneComponent>, nodeName: String) -> Data {
        let items = ControlPlaneComponent.allCases.map { c -> String in
            let name = "\(c.staticPodName)-\(nodeName)"
            return ready.contains(c) ? readyPodJSON(name: name) : pendingPodJSON(name: name)
        }
        return podListJSON(items: items)
    }

    /// 空の pods レスポンス (items: [])。
    static let empty: Data = podListJSON(items: [])

    // MARK: JSON helpers

    private static func podListJSON(items: [String]) -> Data {
        let body = """
        {
            "apiVersion": "v1",
            "kind": "PodList",
            "items": [\(items.joined(separator: ","))]
        }
        """
        return body.data(using: .utf8)!
    }

    private static func readyPodJSON(name: String) -> String {
        """
        {
            "metadata": {"name": "\(name)", "namespace": "kube-system"},
            "status": {
                "phase": "Running",
                "conditions": [{"type": "Ready", "status": "True"}],
                "containerStatuses": [{"ready": true}]
            }
        }
        """
    }

    private static func pendingPodJSON(name: String) -> String {
        """
        {
            "metadata": {"name": "\(name)", "namespace": "kube-system"},
            "status": {
                "phase": "Pending"
            }
        }
        """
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
        // 1 回目: 接続拒否 (unreachable)
        // 2 回目: 503 (reachable だが not ready)
        // 3 回目以降: 200 OK (ready) + Phase B 用 pod 一覧 (全 Ready)
        let client = ScriptedHealthClient([
            .error("connection refused"),            // /readyz 1回目
            .http(statusCode: 503, body: nil),       // /readyz 2回目
            .http(statusCode: 200, body: nil),       // /readyz 3回目 → Phase A 完了
            .http(statusCode: 200, body: PodFixtures.allReady(nodeName: nodeName)), // Phase B
        ])

        nonisolated(unsafe) var progressEvents: [ReadinessProgress] = []
        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .seconds(5),
            pollInterval: .milliseconds(10),  // テストを速く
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
        // Phase B 1回目: etcd のみ Ready
        // Phase B 2回目: etcd + apiserver Ready
        // Phase B 3回目: 全 5 コンポーネント Ready
        let etcdOnly: Set<ControlPlaneComponent> = [.etcd]
        let etcdAndApi: Set<ControlPlaneComponent> = [.etcd, .kubeApiserver]
        let client = ScriptedHealthClient([
            .http(statusCode: 200, body: nil),   // /readyz → Phase A 完了
            .http(statusCode: 200, body: PodFixtures.onlyReady(etcdOnly, nodeName: nodeName)),
            .http(statusCode: 200, body: PodFixtures.onlyReady(etcdAndApi, nodeName: nodeName)),
            .http(statusCode: 200, body: PodFixtures.allReady(nodeName: nodeName)),
        ])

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
        // Phase A: 即成功、Phase B: etcd のみ Ready のまま永続
        let etcdOnly: Set<ControlPlaneComponent> = [.etcd]

        let client = ScriptedHealthClient([
            .http(statusCode: 200, body: nil),   // /readyz → Phase A 完了
            .http(statusCode: 200, body: PodFixtures.onlyReady(etcdOnly, nodeName: nodeName)),
        ])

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
        let client = ScriptedHealthClient([
            .http(statusCode: 200, body: nil),   // /readyz
            .http(statusCode: 200, body: PodFixtures.allReady(nodeName: nodeName)),
        ])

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
        let client = ScriptedHealthClient([
            .error("not yet"),                   // /readyz 1回目 → unreachable
            .http(statusCode: 200, body: nil),   // /readyz 2回目 → Phase A 完了
            .http(statusCode: 200, body: PodFixtures.allReady(nodeName: nodeName)),
        ])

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
        let client = ScriptedHealthClient([
            .error("refused"),
            .http(statusCode: 503, body: nil),
            .error("refused again"),
            .http(statusCode: 200, body: nil),   // Phase A 完了
            .http(statusCode: 200, body: PodFixtures.allReady(nodeName: nodeName)),
        ])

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

    // MARK: - Phase B: pod 一覧取得エラー (接続失敗) は継続として扱う

    @Test("Phase B: pod 一覧取得が一時的に失敗しても待ち続ける")
    func phaseBListPodsTransientError() async {
        // Phase A: 即成功
        // Phase B 1回目: pod 一覧取得エラー → 空配列扱いで継続
        // Phase B 2回目: 全 Ready
        let client = ScriptedHealthClient([
            .http(statusCode: 200, body: nil),      // /readyz
            .error("pod list failed"),               // Phase B 1回目エラー
            .http(statusCode: 200, body: PodFixtures.allReady(nodeName: nodeName)),
        ])

        let waiter = ControlPlaneReadiness(
            client: client,
            nodeName: nodeName,
            timeout: .seconds(5),
            pollInterval: .milliseconds(10),
            logger: logger
        )

        let result = await waiter.wait { _ in }

        #expect(result.success, "一時的なエラーがあっても最終的に成功すること")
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
