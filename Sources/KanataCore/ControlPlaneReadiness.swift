// ControlPlaneReadiness — コントロールプレーンが完全に起動するまで待機するコンポーネント。
//
// 責務:
//   Phase A: apiserver の /readyz が ok を返すまでポーリングする。
//            接続拒否 / TLS 未準備は「まだ待つ」扱いにし、throw しない。
//   Phase B: kube-system 名前空間の 5 つのコントロールプレーン mirror pod が
//            すべて Running かつ Ready==True になるまでポーリングする。
//   各ステップの進捗を onProgress コールバックで呼び出し元に通知する。
//   タイムアウト時は ReadinessResult に未準備コンポーネント一覧を入れて返す。
//
// 設計メモ:
//   - stdout には何も出力しない。進捗通知は onProgress クロージャ経由のみ。
//   - ControlPlaneHealthClient (Task 1 / api) を使い HTTP と JSON デコードを委譲する。
//   - Sendable / actor-safe: actor 隔離なし、状態なし、純粋な async 関数のみ。
//
// mirror pod 名前規則:
//   kubelet 準拠 `<component>-<nodeName>` (StaticPodSource.mirrorPodName に準拠)
//
// 参照: docs/adr/0021-multi-cluster.md, Sources/StaticPodSource/StaticPodSource.swift

import Foundation
import Logging

// MARK: - ControlPlaneComponent

/// コントロールプレーンを構成する 5 コンポーネント。
public enum ControlPlaneComponent: String, CaseIterable, Sendable, Hashable, CustomStringConvertible {
    case etcd                  = "etcd"
    case kubeApiserver         = "kube-apiserver"
    case kubeControllerManager = "kube-controller-manager"
    case kubeScheduler         = "kube-scheduler"
    case coredns               = "coredns"

    /// kube-system に登録される mirror pod 名の prefix (nodeName は caller が付加する)。
    public var staticPodName: String { rawValue }

    public var description: String { rawValue }
}

// MARK: - ReadinessProgress

/// onProgress コールバックで呼び出し元に渡す進捗イベント。
public enum ReadinessProgress: Sendable {
    /// Phase A: apiserver のヘルスチェック中。`attempt` は試行回数(1 起算)。
    case apiserverWaiting(attempt: Int)
    /// Phase A: apiserver が /readyz ok を返した。
    case apiserverReady
    /// Phase B: 指定コンポーネントの Ready 状態が変化した。
    case componentReady(ControlPlaneComponent)
    /// Phase B: 現時点で何個が Ready か。
    case progress(ready: Int, total: Int)
    /// Phase C: default ServiceAccount を待機中。`attempt` は試行回数(1 起算)。
    case serviceAccountWaiting(attempt: Int)
    /// Phase C: default/default ServiceAccount が作成された(pod 作成可能)。
    case defaultServiceAccountReady
}

// MARK: - ComponentStatus

/// Phase B で各コンポーネントの最終状態を表す。
public struct ComponentStatus: Sendable {
    public let component: ControlPlaneComponent
    public let isReady: Bool
    /// 発見できた pod 名 (存在しない場合は nil)。
    public let podName: String?
}

// MARK: - ReadinessResult

/// wait() の返り値。
public struct ReadinessResult: Sendable {
    /// コントロールプレーンがすべて Ready だった場合 true。
    public let success: Bool
    /// 各コンポーネントの最終状態。
    public let components: [ComponentStatus]
    /// タイムアウトまでに経過した時間。
    public let elapsed: Duration

    /// 未準備のコンポーネント一覧(エラーメッセージ生成用)。
    public var notReady: [ControlPlaneComponent] {
        components.filter { !$0.isReady }.map { $0.component }
    }
}

// MARK: - ControlPlaneReadiness

/// コントロールプレーンの起動完了を待機する。
///
/// スレッドセーフ: 状態を持たない struct + async 関数のみ。Sendable。
public struct ControlPlaneReadiness: Sendable {

    // MARK: 設定

    /// apiserver ヘルスプローブと pod 一覧取得に使うクライアント。
    private let health: ControlPlaneHealthClient

    /// mirror pod を検索する際の node 名 (mirror pod 名 = `<component>-<nodeName>`)。
    private let nodeName: String

    /// Phase A + Phase B 合計のタイムアウト。デフォルト 300 秒。
    public let timeout: Duration

    /// ポーリング間隔。デフォルト 3 秒。
    public let pollInterval: Duration

    private let logger: Logger

    // MARK: - 初期化

    /// - Parameters:
    ///   - client: `/readyz` および `/api/v1/namespaces/kube-system/pods` を GET できるクライアント。
    ///   - nodeName: コントロールプレーンが動く VM のノード名。mirror pod 名の解決に使う。
    ///   - timeout: 全フェーズ合計のタイムアウト (デフォルト: 300 秒)。
    ///   - pollInterval: ポーリング間隔 (デフォルト: 3 秒)。
    ///   - logger: ロガー。
    public init(
        client: any RawRestClient,
        nodeName: String,
        timeout: Duration = .seconds(300),
        pollInterval: Duration = .seconds(3),
        logger: Logger = Logger(label: "kanata.cp-readiness")
    ) {
        self.health = ControlPlaneHealthClient(
            client: client,
            logger: logger
        )
        self.nodeName = nodeName
        self.timeout = timeout
        self.pollInterval = pollInterval
        self.logger = logger
    }

    // MARK: - Public API

    /// コントロールプレーンが完全に起動するまでブロックする。
    ///
    /// - Parameter onProgress: 進捗イベントを受け取るクロージャ。呼び出しはシリアル。
    /// - Returns: 成功 / タイムアウトを含む `ReadinessResult`。throw しない。
    public func wait(onProgress: @Sendable (ReadinessProgress) async -> Void) async -> ReadinessResult {
        let started = ContinuousClock.now

        // Phase A: apiserver /readyz
        let phaseAOk = await waitForApiserver(started: started, onProgress: onProgress)
        guard phaseAOk else {
            let elapsed = ContinuousClock.now - started
            logger.warning(
                "ControlPlaneReadiness: timed out waiting for apiserver",
                metadata: ["elapsed": .string("\(elapsed)")]
            )
            let statuses = ControlPlaneComponent.allCases.map {
                ComponentStatus(component: $0, isReady: false, podName: nil)
            }
            return ReadinessResult(success: false, components: statuses, elapsed: elapsed)
        }

        await onProgress(.apiserverReady)
        logger.info("ControlPlaneReadiness: apiserver /readyz ok")

        // Phase B: mirror pod 準備確認
        let phaseB = await waitForComponents(started: started, onProgress: onProgress)
        guard phaseB.success else { return phaseB }

        // Phase C: default ServiceAccount 待機。
        // kube-controller-manager の serviceaccount controller が default/default SA を
        // 作成するまで待つ。これが無いと直後の `kubectl run` が
        // "error looking up service account default/default" で Forbidden になる。
        // CP コンポーネントが全 Ready でも SA 作成にはラグがあるため、ここで latch する。
        let phaseCOk = await waitForDefaultServiceAccount(started: started, onProgress: onProgress)
        let elapsed = ContinuousClock.now - started
        guard phaseCOk else {
            logger.warning(
                "ControlPlaneReadiness: timed out waiting for default ServiceAccount",
                metadata: ["elapsed": .string("\(elapsed)")]
            )
            // CP は Ready だが SA 未作成 → pod 作成不能なので success=false で返す。
            return ReadinessResult(success: false, components: phaseB.components, elapsed: elapsed)
        }

        await onProgress(.defaultServiceAccountReady)
        logger.info(
            "ControlPlaneReadiness: default ServiceAccount ready",
            metadata: ["elapsed": .string("\(elapsed)")]
        )
        return ReadinessResult(success: true, components: phaseB.components, elapsed: elapsed)
    }

    // MARK: - Phase A

    /// `/readyz` が ok を返すまでポーリングする。到達したら true、タイムアウトで false。
    private func waitForApiserver(
        started: ContinuousClock.Instant,
        onProgress: @Sendable (ReadinessProgress) async -> Void
    ) async -> Bool {
        var attempt = 0
        while true {
            guard ContinuousClock.now - started < timeout else { return false }
            guard !Task.isCancelled else { return false }

            attempt += 1
            await onProgress(.apiserverWaiting(attempt: attempt))

            let result = await health.probeReadyz()
            if result.isReady {
                return true
            }

            logger.debug(
                "ControlPlaneReadiness: apiserver not ready yet",
                metadata: ["attempt": .string("\(attempt)"), "result": .string("\(result)")]
            )

            let remaining = timeout - (ContinuousClock.now - started)
            let sleep = remaining < pollInterval ? remaining : pollInterval
            guard sleep > .zero else { return false }
            try? await Task.sleep(for: sleep)
        }
    }

    // MARK: - Phase B

    /// kube-system の mirror pod がすべて Ready になるまでポーリングする。
    /// 1回の大きな listPods ではなく、コンポーネントごとに個別 GET(小レスポンス)を使う。
    /// 各 GET が成功するたびに readySet へ latch を累積させる。
    private func waitForComponents(
        started: ContinuousClock.Instant,
        onProgress: @Sendable (ReadinessProgress) async -> Void
    ) async -> ReadinessResult {
        var readySet: Set<ControlPlaneComponent> = []
        let total = ControlPlaneComponent.allCases.count

        while true {
            guard ContinuousClock.now - started < timeout else { break }
            guard !Task.isCancelled else { break }

            // コンポーネントごとに個別 GET。latch 済みはスキップして負荷削減。
            for component in ControlPlaneComponent.allCases where !readySet.contains(component) {
                let mirrorName = "\(component.staticPodName)-\(nodeName)"
                do {
                    let pod = try await health.getPod(name: mirrorName, namespace: "kube-system")
                    if let pod = pod, pod.isReady {
                        readySet.insert(component)
                        await onProgress(.componentReady(component))
                        logger.info(
                            "ControlPlaneReadiness: component Ready",
                            metadata: ["component": .string(component.rawValue),
                                       "pod": .string(mirrorName)]
                        )
                    }
                } catch {
                    // transient エラー: 警告ログして未確認のまま poll 継続
                    logger.warning(
                        "ControlPlaneReadiness: getPod error (keep waiting)",
                        metadata: ["component": .string(component.rawValue),
                                   "error": .string("\(error)")]
                    )
                }
            }

            await onProgress(.progress(ready: readySet.count, total: total))

            if readySet.count == total {
                let elapsed = ContinuousClock.now - started
                logger.info(
                    "ControlPlaneReadiness: all components Ready",
                    metadata: ["elapsed": .string("\(elapsed)")]
                )
                let statuses = ControlPlaneComponent.allCases.map { component in
                    ComponentStatus(
                        component: component,
                        isReady: true,
                        podName: "\(component.staticPodName)-\(nodeName)"
                    )
                }
                return ReadinessResult(success: true, components: statuses, elapsed: elapsed)
            }

            let remaining = timeout - (ContinuousClock.now - started)
            let sleep = remaining < pollInterval ? remaining : pollInterval
            guard sleep > .zero else { break }
            try? await Task.sleep(for: sleep)
        }

        // タイムアウト: readySet を真として最終 status を組む(余計な大 LIST は打たない)
        let elapsed = ContinuousClock.now - started
        let finalStatuses: [ComponentStatus] = ControlPlaneComponent.allCases.map { component in
            let isReady = readySet.contains(component)
            return ComponentStatus(
                component: component,
                isReady: isReady,
                podName: isReady ? "\(component.staticPodName)-\(nodeName)" : nil
            )
        }

        logger.warning(
            "ControlPlaneReadiness: timed out waiting for components",
            metadata: [
                "elapsed": .string("\(elapsed)"),
                "not_ready": .string(
                    finalStatuses.filter { !$0.isReady }
                        .map { $0.component.rawValue }
                        .joined(separator: ", ")
                ),
            ]
        )
        return ReadinessResult(success: false, components: finalStatuses, elapsed: elapsed)
    }

    // MARK: - Phase C

    /// `default` namespace の `default` ServiceAccount が作成されるまでポーリングする。
    /// 到達したら true、共有タイムアウト超過 / キャンセルで false。
    /// 404 (未作成) と transient エラーはどちらも「まだ待つ」として継続する。
    private func waitForDefaultServiceAccount(
        started: ContinuousClock.Instant,
        onProgress: @Sendable (ReadinessProgress) async -> Void
    ) async -> Bool {
        var attempt = 0
        while true {
            guard ContinuousClock.now - started < timeout else { return false }
            guard !Task.isCancelled else { return false }

            attempt += 1
            await onProgress(.serviceAccountWaiting(attempt: attempt))

            do {
                if try await health.serviceAccountExists(name: "default", namespace: "default") {
                    return true
                }
                logger.debug(
                    "ControlPlaneReadiness: default ServiceAccount not yet",
                    metadata: ["attempt": .string("\(attempt)")]
                )
            } catch {
                // transient エラー: 警告ログして poll 継続
                logger.debug(
                    "ControlPlaneReadiness: serviceAccount check error (keep waiting)",
                    metadata: ["attempt": .string("\(attempt)"), "error": .string("\(error)")]
                )
            }

            let remaining = timeout - (ContinuousClock.now - started)
            let sleep = remaining < pollInterval ? remaining : pollInterval
            guard sleep > .zero else { return false }
            try? await Task.sleep(for: sleep)
        }
    }
}
