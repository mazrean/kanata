import Foundation
import KanataCore
import Logging
import PodRuntime
import StaticPodSource
import SwiftkubeClient
import SwiftkubeModel

// NOTE: PodLogIndex は KanataCore で定義されている。PodController はそこに適合する。

// MARK: - K8sEventClient

/// SwiftkubeClient の Event 作成を抽象化するプロトコル。
public protocol K8sEventClient: Sendable {
    func createEvent(namespace: String, _ event: core.v1.Event) async throws -> core.v1.Event
}

extension KubernetesClient: K8sEventClient {
    public func createEvent(namespace: String, _ event: core.v1.Event) async throws -> core.v1.Event {
        try await namespaceScoped(for: core.v1.Event.self).create(inNamespace: .namespace(namespace), event)
    }
}

// MARK: - PodController

/// Pod の watch → reconcile → status/Event PUT を管理するコントローラ。
///
/// 責務:
/// - `PodInformer` からのイベントをワークキューに積む
/// - 非対応フィールドを検出して Pod Failed + Event を記録する
/// - 対応フィールドの Pod を `PodRuntime` に渡して起動・削除する
/// - Pod status を raw JSON PUT (+ conflict リトライ) で更新する
/// - Kubernetes Event を発行する (Pulling/Pulled/Created/Started/Killing)
public actor PodController {
    private let config: KanataConfig
    private let podClient: any K8sPodClient
    private let eventClient: any K8sEventClient
    private let rawRestClient: any RawRestClient
    private let podRuntime: any PodRuntime
    private let resolver: Resolver
    private let logger: Logger
    /// このノードの gateway 文脈。startPod 時に PodRuntime へ渡す(N-7)。
    private let nodeNetworkContext: NodeNetworkContext

    /// probe 実行に使う ExecRunner (PodRuntime が実装)。
    private let execRunner: (any ExecRunner)?
    /// liveness/startup 失敗時の再起動ドライバ (#33 完成後に注入)。
    private let restarter: (any ContainerRestarter)?
    /// static pod manifest ディレクトリからイベントを受け取るソース。nil のとき static pod 機能は無効。
    private let staticPodSource: (any StaticPodEventSource)?
    /// mirror pod を apiserver に POST/DELETE するクライアント。nil のとき mirror pod 生成は行わない。
    private let mirrorPodClient: (any MirrorPodClient)?

    /// 実行中の TokenManager と対応する Task。uid → (manager, task)
    private var tokenManagerTasks: [String: Task<Void, Never>] = [:]

    /// 各コンテナの readiness 状態。uid → containerName → isReady
    /// probe がない場合は nil (条件なし=Ready とみなす)。
    private var containerReadiness: [String: [String: Bool]] = [:]

    /// probe 管理。uid ごとに ProbeRunner を保持する。
    private var probeController = PodProbeController()

    /// informer への参照。start() が呼ばれた後に設定される。
    /// PodLogIndex.podUID が informer キャッシュから (ns, name) → uid を引くために使う。
    var informer: PodInformer?

    public init(
        config: KanataConfig,
        podClient: any K8sPodClient,
        eventClient: any K8sEventClient,
        rawRestClient: any RawRestClient,
        podRuntime: any PodRuntime,
        resolver: Resolver,
        nodeNetworkContext: NodeNetworkContext,
        execRunner: (any ExecRunner)? = nil,
        restarter: (any ContainerRestarter)? = nil,
        staticPodSource: (any StaticPodEventSource)? = nil,
        mirrorPodClient: (any MirrorPodClient)? = nil,
        logger: Logger
    ) {
        self.config = config
        self.podClient = podClient
        self.eventClient = eventClient
        self.rawRestClient = rawRestClient
        self.podRuntime = podRuntime
        self.resolver = resolver
        self.nodeNetworkContext = nodeNetworkContext
        self.execRunner = execRunner
        self.restarter = restarter
        self.staticPodSource = staticPodSource
        self.mirrorPodClient = mirrorPodClient
        self.logger = logger
    }

    // MARK: - Public API

    /// コントローラを起動する。タスクキャンセルで停止。
    public func start() async throws {
        logger.info("PodController starting", metadata: ["node": .string(config.nodeName)])

        // kanata 再起動後に生存 shim を再接続
        let recovered = (try? await podRuntime.recoverPods()) ?? []
        if !recovered.isEmpty {
            logger.info("PodController: recovered pods",
                        metadata: ["count": .stringConvertible(recovered.count)])
        }

        let (eventStream, continuation) = AsyncStream<PodWatchEvent>.makeStream()
        let informer = PodInformer(
            podClient: podClient,
            nodeName: config.nodeName,
            logger: logger,
            eventContinuation: continuation
        )
        self.informer = informer

        // shim が自然終了したとき (restartPolicy: Never で全コンテナ完了) に
        // reconcilePod を再トリガーして Succeeded/Failed に遷移させる。
        await podRuntime.setExitCallback { [weak self] uid in
            guard let self else { return }
            await self.triggerReconcileForUID(uid)
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                await informer.run()
            }
            group.addTask { [self] in
                try await self.runReconcileLoop(events: eventStream)
            }
            // static pod イベントループ。
            // informer/apiserver の接続状態から完全に独立して動く必要がある(bootstrap
            // chicken-and-egg: apiserver が static pod として起動する間も reconcile が必要)。
            // runStaticPodLoop は非 throws でエラーを吸収するため、このタスクは
            // キャンセルされるまで終了しない = informer/reconcile を殺さない。
            if let source = staticPodSource {
                group.addTask { [self] in
                    await self.runStaticPodLoop(source: source)
                }
            }
            do {
                try await group.next()
                group.cancelAll()
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    /// shim exit callback から呼ばれる。uid で Pod を取得して reconcilePod を再実行する。
    private func triggerReconcileForUID(_ uid: String) async {
        logger.debug("PodController: shim exited, triggering reconcile",
                     metadata: ["uid": .string(uid)])
        // uid で Pod を検索する (namespace は不明なので default から試みる)
        // PodInformer の cached list から取得するのが理想だが、簡便のため
        // getAllPods を使って node 上の Pod から uid で検索する。
        do {
            let (pods, _) = try await podClient.listPods(nodeName: config.nodeName)
            guard let pod = pods.first(where: { $0.metadata?.uid == uid }) else {
                logger.warning("PodController: triggerReconcile: pod not found",
                               metadata: ["uid": .string(uid)])
                return
            }
            try await reconcilePod(pod)
        } catch {
            logger.warning("PodController: triggerReconcile failed",
                           metadata: ["uid": .string(uid), "error": .string("\(error)")])
        }
    }

    // MARK: - Static pod loop

    /// static pod イベントストリームを消費する。
    /// apiserver への接続に依存せず、エラーは握りつぶしてキャンセルまで継続する。
    /// reconcile は informer ループと同じ `reconcilePod` / `reconcileDeletedPod` 経路を使う。
    /// イベントごとに独立した Task で並列実行する。
    /// 二重起動は PodRuntimeImpl.startingPods セット + reconcilePod の冪等性(getPodStatus 確認)で防ぐ。
    private func runStaticPodLoop(source: any StaticPodEventSource) async {
        logger.info("PodController: static pod loop started")
        for await event in source.events {
            guard !Task.isCancelled else { break }
            // etcd/apiserver を並列起動するため、イベントごとに非同期 Task で処理する。
            // エラーはログして握りつぶし、ループ自体はキャンセルまで継続する。
            Task {
                guard !Task.isCancelled else { return }
                do {
                    try await self.reconcileStaticPodEvent(event)
                } catch {
                    self.logger.warning("PodController: static pod reconcile error",
                                        metadata: ["error": .string("\(error)")])
                }
            }
        }
        logger.info("PodController: static pod loop stopped")
    }

    /// static pod イベントを reconcile 経路に流す。
    private func reconcileStaticPodEvent(_ event: StaticPodEvent) async throws {
        switch event {
        case .upserted(let pod):
            try await reconcilePod(pod)
            // mirror pod を再試行ループで生成し、作成後に現在の runtime status を push する。
            // apiserver 不在・エラーは握りつぶし、static pod の実行をブロックしない。
            if let client = mirrorPodClient {
                Task { [weak self] in
                    guard let self else { return }
                    await self.ensureMirrorPodWithStatus(pod: pod, client: client)
                }
            }
        case .removed(let uid):
            // uid のみ。manifest ファイルから Pod オブジェクトが消えた後なので
            // stopPod で VM を停止する。IP 解放は PodRuntime 側が uid で管理している。
            do {
                try await podRuntime.stopPod(uid: uid, gracePeriod: .seconds(30))
            } catch PodRuntimeError.podNotFound {
                // 既に停止済み — 無視
            }
            logger.info("PodController: static pod removed", metadata: ["uid": .string(uid)])
        }
    }

    /// mirror pod 作成を成功まで再試行し、作成後に現在の runtime status を push する。
    ///
    /// - apiserver が起動中(connectTimeout 等)の間は ensureMirrorPod が失敗し続ける。
    /// - 再試行ループ(最大 36 回、指数 backoff base 2s〜max 10s)で数分をカバーする。
    /// - 終了条件は「mirror 名で getPod が成功する=mirror pod が apiserver に実在する」こと。
    ///   updatePodStatus は getPod 404 を黙って return するため、その成否は終了判定に使えない
    ///   (mirror pod 未作成のまま break してしまうため)。実在確認後に現在の runtime status を
    ///   push し、以降は watch/reconcile 機構に委ねて break する。
    /// - static pod の実行はブロックしない(エラーはすべて握りつぶす)。
    private func ensureMirrorPodWithStatus(
        pod: core.v1.Pod,
        client: any MirrorPodClient,
        retryIntervals: [Duration]? = nil
    ) async {
        guard let uid = pod.metadata?.uid,
              let name = pod.metadata?.name else { return }
        let namespace = pod.metadata?.namespace ?? "kube-system"
        // static pod → mirror 名(getPod / status PUT で使う apiserver 上の名前)。
        guard let mirrorName = apiserverPodName(for: pod) else { return }

        // テスト注入可能な間隔リスト。nil のとき指数 backoff(base 2s〜max 10s)を使う。
        let intervals: [Duration]? = retryIntervals
        let maxAttempts = intervals.map { $0.count } ?? 36

        var attempt = 0
        while attempt < maxAttempts {
            guard !Task.isCancelled else { break }

            // mirror pod 作成(冪等。create 失敗は握りつぶす)。
            await ensureMirrorPod(pod: pod, client: client)

            // mirror pod が apiserver に実在するか明示確認する。
            // updatePodStatus は getPod 404 を黙って return するため、それを早期終了の
            // 証拠にはできない(mirror pod 未作成のまま break してしまう)。
            // mirror 名で getPod が成功する=create が apiserver に届いた、を終了条件にする。
            let mirrorExists = (try? await podClient.getPod(namespace: namespace, name: mirrorName)) != nil
            if mirrorExists {
                // 現在の runtime status を push してから break する。
                if let status = try? await podRuntime.getPodStatus(uid: uid),
                   status.phase == "Running" || status.phase == "Succeeded" || status.phase == "Failed" {
                    try? await updatePodStatus(pod: pod, runtimeStatus: status)
                }
                logger.info("PodController: mirror pod exists, status pushed, handing off to reconcile",
                            metadata: ["name": .string(name), "uid": .string(uid)])
                return
            }

            // mirror pod まだ不在(getPod 404)→ break せず backoff して再試行。
            logger.debug("PodController: mirror pod not yet present, will retry",
                         metadata: ["name": .string(name), "attempt": .stringConvertible(attempt + 1)])

            // backoff sleep
            let sleepDuration: Duration
            if let intervals {
                sleepDuration = intervals[attempt]
            } else {
                // 指数 backoff: 2s * 2^attempt、上限 10s
                let expSeconds = min(2 * (1 << min(attempt, 10)), 10)
                sleepDuration = .seconds(expSeconds)
            }
            attempt += 1
            try? await Task.sleep(for: sleepDuration)
        }

        if attempt >= maxAttempts {
            logger.warning("PodController: mirror pod creation/status push gave up after \(maxAttempts) attempts",
                           metadata: ["name": .string(name), "uid": .string(uid)])
        }
    }

    /// mirror pod を apiserver に best-effort POST する。
    /// 失敗しても static pod の動作には影響しない(完全にデカップルした背景処理)。
    private func ensureMirrorPod(pod: core.v1.Pod, client: any MirrorPodClient) async {
        guard let name = pod.metadata?.name else { return }
        let namespace = pod.metadata?.namespace ?? "kube-system"

        var annotations = pod.metadata?.annotations ?? [:]
        let stableUID = annotations[StaticPodSource.MirrorAnnotation.mirror]
            ?? pod.metadata?.uid
            ?? UUID().uuidString

        // architect が付与済みのアノテーションは二重付与しない
        if annotations[StaticPodSource.MirrorAnnotation.mirror] == nil {
            annotations[StaticPodSource.MirrorAnnotation.mirror] = stableUID
        }
        if annotations[StaticPodSource.MirrorAnnotation.source] == nil {
            annotations[StaticPodSource.MirrorAnnotation.source] = "file"
        }
        // hash はソースが付与済みでなければスキップ(バイト列が不明なため)

        let mirrorName = StaticPodSource.mirrorPodName(
            staticPodName: name, nodeName: config.nodeName)

        var mirrorMeta = pod.metadata ?? meta.v1.ObjectMeta()
        mirrorMeta.name = mirrorName
        mirrorMeta.namespace = namespace
        mirrorMeta.uid = nil            // apiserver が採番する
        mirrorMeta.resourceVersion = nil
        mirrorMeta.annotations = annotations

        var mirrorPod = pod
        mirrorPod.metadata = mirrorMeta

        do {
            _ = try await client.createPod(namespace: namespace, mirrorPod)
            logger.info("PodController: mirror pod created",
                        metadata: ["name": .string(mirrorName), "namespace": .string(namespace)])
        } catch {
            logger.debug("PodController: mirror pod create skipped (apiserver unavailable or already exists)",
                         metadata: ["name": .string(mirrorName), "error": .string("\(error)")])
        }
    }

    // MARK: - Reconcile loop

    private func runReconcileLoop(events: AsyncStream<PodWatchEvent>) async throws {
        for await event in events {
            try Task.checkCancellation()
            do {
                try await reconcile(event: event)
            } catch {
                logger.warning("PodController: reconcile error",
                               metadata: ["error": .string("\(error)")])
            }
        }
    }

    private func reconcile(event: PodWatchEvent) async throws {
        switch event {
        case .added(let pod), .modified(let pod):
            try await reconcilePod(pod)
        case .deleted(let pod):
            try await reconcileDeletedPod(pod)
        }
    }

    /// Pod の追加・変更を処理する。
    private func reconcilePod(_ pod: core.v1.Pod) async throws {
        guard let uid = pod.metadata?.uid,
              let namespace = pod.metadata?.namespace,
              let name = pod.metadata?.name else { return }

        // mirror pod (kubernetes.io/config.mirror アノテーション付き) は apiserver 可視化用の
        // 影武者であり、実体は static pod ソース経由 (決定論的 UID) で既に起動済み。
        // apiserver watch で戻ってきた mirror pod を再 startPod すると、static pod 本体と
        // 同じ固定 IP で二重起動して両者が衝突・死亡する。mirror pod は VM を持たないため
        // ここで早期 return する (status push は handleReadinessChange が mirror 名宛てに別途行う)。
        // 注: static pod ソースが emit するイベント側 pod には mirror アノテーションは付かない
        //     (StaticPodSource.scan は本体に source/hash/static-pod のみ付与し、mirror は別コピー)。
        if pod.metadata?.annotations?[StaticPodSource.MirrorAnnotation.mirror] != nil {
            logger.debug("PodController: skipping mirror pod (apiserver-visible shadow of static pod)",
                         metadata: ["namespace": .string(namespace), "name": .string(name)])
            return
        }

        // kube-system / kube-public / kube-node-lease の Pod はスキップ。
        // DaemonSet(kindnet 等)が virtual-kubelet Node にスケジュールされる場合があるが、
        // これらは VM で実行できないため無視する。
        // ただし static pod (annotation kanata.io/static-pod: "true") は kube-system でも処理する。
        let isStaticPod = pod.metadata?.annotations?["kanata.io/static-pod"] == "true"
        let systemNamespaces: Set<String> = ["kube-system", "kube-public", "kube-node-lease"]
        if systemNamespaces.contains(namespace) && !isStaticPod {
            logger.debug("PodController: skipping system namespace pod",
                         metadata: ["namespace": .string(namespace), "name": .string(name)])
            return
        }

        // deletionTimestamp がセットされていたら graceful 削除フロー
        if pod.metadata?.deletionTimestamp != nil {
            logger.info("PodController: deletionTimestamp detected",
                        metadata: ["namespace": .string(namespace), "name": .string(name)])
            // PodRuntime に pod が存在しない場合は既に停止済み。
            // Succeeded の status が既に PUT 済みのため再度 stop → status PUT は不要。
            // この確認なしで stopPodGracefully を呼ぶと、PUT が watch イベントを起こして
            // deletionTimestamp ループになる。
            let existingStatus = try? await podRuntime.getPodStatus(uid: uid)
            guard existingStatus != nil else {
                logger.debug("PodController: pod already stopped, skipping",
                             metadata: ["namespace": .string(namespace), "name": .string(name)])
                return
            }
            let gracePeriod = Duration.seconds(Int(pod.spec?.terminationGracePeriodSeconds ?? 30))
            try await stopPodGracefully(pod: pod, gracePeriod: gracePeriod)
            return
        }

        // 非対応フィールドのバリデーション
        if let reason = validatePodSpec(pod) {
            logger.warning("PodController: unsupported field, failing pod",
                           metadata: ["uid": .string(uid), "reason": .string(reason)])
            try await failPod(pod: pod, reason: reason)
            try await emitEvent(pod: pod, reason: "UnsupportedField",
                                message: reason, eventType: "Warning")
            return
        }

        // 既に Running / Succeeded / Failed なら何もしない(冪等)
        // Succeeded/Failed は restartPolicy: Never の Pod が正常/異常終了した後の終端状態。
        // shim が停止して getPodStatus が nil を返しても、K8s 側の phase が既に Succeeded/Failed
        // なら再起動しない。
        let podPhase = pod.status?.phase ?? ""
        if podPhase == "Succeeded" || podPhase == "Failed" {
            return
        }
        if let status = try await podRuntime.getPodStatus(uid: uid) {
            switch status.phase {
            case "Pending":
                // startPod または restart が進行中 — 何もしない
                return
            case "Running":
                // Running — status を PUT して restartCount などを最新化する
                try await updatePodStatus(pod: pod, runtimeStatus: status)
                return
            case "Succeeded":
                // 全コンテナが正常終了 — phase を Succeeded に PUT して終わり
                try await updatePodStatus(pod: pod, runtimeStatus: status)
                return
            case "Failed":
                // コンテナが異常終了 — phase を Failed に PUT して終わり
                try await updatePodStatus(pod: pod, runtimeStatus: status)
                return
            default:
                break
            }
        }

        // Pod を起動する
        try await startPod(pod)
    }

    /// Pod の削除を処理する。
    private func reconcileDeletedPod(_ pod: core.v1.Pod) async throws {
        guard let uid = pod.metadata?.uid,
              let namespace = pod.metadata?.namespace else { return }
        let systemNamespaces: Set<String> = ["kube-system", "kube-public", "kube-node-lease"]
        if systemNamespaces.contains(namespace) { return }
        let gracePeriod = Duration.seconds(Int(pod.spec?.terminationGracePeriodSeconds ?? 30))
        do {
            try await podRuntime.stopPod(uid: uid, gracePeriod: gracePeriod)
        } catch PodRuntimeError.podNotFound {
            // 既に停止済みなので無視
        }
    }

    // MARK: - Pod lifecycle

    private func startPod(_ pod: core.v1.Pod) async throws {
        guard let uid = pod.metadata?.uid,
              let namespace = pod.metadata?.namespace,
              let name = pod.metadata?.name else { return }

        // emitEvent は best-effort。await しないことで apiserver 不在でもブロックしない。
        Task { try? await self.emitEvent(pod: pod, reason: "Pulling", message: "Pulling images", eventType: "Normal") }

        // Step 1: IP を先に確保する。downwardAPI status.podIP の fieldRef 解決に podIP が必要なため。
        // static pod (annotation kanata.io/static-pod-ip) は採番せず固定 IP を予約する
        // (ADR-0014 案B: vmnet 固定 IP。CP は podSubnet 内の決め打ち IP でリッスンする)。
        let podIP: String
        if let fixedIP = pod.metadata?.annotations?["kanata.io/static-pod-ip"], !fixedIP.isEmpty {
            // 固定 IP を IP プールに登録して採番時の二重払い出しを防ぐ
            await podRuntime.reservePodIP(fixedIP)
            podIP = fixedIP
            logger.info("PodController: using static pod fixed IP",
                        metadata: ["namespace": .string(namespace), "name": .string(name),
                                   "ip": .string(fixedIP)])
        } else {
            do {
                podIP = try await podRuntime.allocatePodIP(uid: uid)
            } catch {
                logger.error("PodController: IP allocation failed",
                             metadata: ["namespace": .string(namespace), "name": .string(name),
                                        "error": .string("\(error)")])
                try await failPod(pod: pod, reason: "IPAllocationFailed: \(error)")
                return
            }
        }

        // Step 2: projected SA token が必要な場合は TokenManager を起動してトークンを先取得する。
        // saTokens は audience → JWT トークン のマップ。
        let saTokens: [String: String]
        if podNeedsServiceAccountToken(pod) {
            let saName = pod.spec?.serviceAccountName ?? "default"
            let audiences = collectSATokenAudiences(pod)
            let tokenManager = TokenManager(
                namespace: namespace,
                serviceAccountName: saName,
                podName: name,
                podUID: uid,
                audiences: audiences,
                expirationSeconds: 3600,
                rawRestClient: rawRestClient,
                logger: logger
            )
            // 最初のトークン発行を待つ。
            // AsyncStream で TokenManager → PodController にトークンを渡す。
            let (firstTokenStream, firstTokenContinuation) =
                AsyncStream<[String: String]>.makeStream()
            let task = Task {
                await tokenManager.run { tokens in
                    firstTokenContinuation.yield(tokens)
                }
            }
            tokenManagerTasks[uid] = task

            // 最初のトークンが来るまで待つ
            var firstTokens: [String: String]? = nil
            for await t in firstTokenStream {
                firstTokens = t
                break
            }
            guard let t = firstTokens else {
                tokenManagerTasks[uid]?.cancel()
                tokenManagerTasks.removeValue(forKey: uid)
                await podRuntime.releasePodIP(ip: podIP)
                logger.error("PodController: TokenRequest returned no token",
                             metadata: ["namespace": .string(namespace), "name": .string(name)])
                try await failPod(pod: pod, reason: "TokenRequestFailed: no token received")
                return
            }
            saTokens = t
        } else {
            saTokens = [:]
        }

        // Step 3: Resolver で ConfigMap/Secret/env/downwardAPI/volume を解決する。
        // 失敗時は確保した IP を解放し Pod を Pending 維持する。
        let spec: PodSpec
        do {
            let resolved = try await resolver.resolve(pod: pod, podIP: podIP, saTokens: saTokens)
            spec = resolved.withPodIP(podIP)
        } catch let err as ResolveError {
            await podRuntime.releasePodIP(ip: podIP)
            tokenManagerTasks[uid]?.cancel()
            tokenManagerTasks.removeValue(forKey: uid)
            logger.warning("PodController: resolve failed, keeping pod Pending",
                           metadata: ["namespace": .string(namespace), "name": .string(name),
                                      "error": .string("\(err)")])
            try await emitEvent(pod: pod, reason: "FailedMount",
                                message: "\(err)", eventType: "Warning")
            return
        } catch {
            await podRuntime.releasePodIP(ip: podIP)
            tokenManagerTasks[uid]?.cancel()
            tokenManagerTasks.removeValue(forKey: uid)
            logger.error("PodController: resolve error",
                         metadata: ["namespace": .string(namespace), "name": .string(name),
                                    "error": .string("\(error)")])
            try await failPod(pod: pod, reason: "ResolveFailed: \(error)")
            return
        }

        logger.info("PodController: starting pod",
                    metadata: ["namespace": .string(namespace), "name": .string(name)])

        Task { try? await self.emitEvent(pod: pod, reason: "Pulled", message: "Images pulled", eventType: "Normal") }
        Task { try? await self.emitEvent(pod: pod, reason: "Created", message: "Pod VM created", eventType: "Normal") }

        // N-7: nodeNetworkContext は init で注入済み。自ノードの gateway IP/UID を渡す。
        // CP 静的 Pod (kanata.io/static-pod: "true") は vmnet host bridge (.1) を gateway に使う。
        // これにより ホスト APIServerProxy が apiserver VM に直接 ARP/TCP 接続できる。
        let isStaticPod = pod.metadata?.annotations?["kanata.io/static-pod"] == "true"
        let nodeContext = isStaticPod
            ? NodeNetworkContext(gatewayIP: nodeNetworkContext.gatewayIP,
                                 gatewayUID: nodeNetworkContext.gatewayUID,
                                 useHostGateway: true)
            : nodeNetworkContext
        let status: PodRuntimeStatus
        do {
            status = try await podRuntime.startPod(pod: spec, nodeContext: nodeContext)
        } catch {
            logger.error("PodController: startPod failed",
                         metadata: ["namespace": .string(namespace), "name": .string(name),
                                    "error": .string("\(error)")])
            try await failPod(pod: pod, reason: "StartFailed: \(error)")
            return
        }

        Task { try? await self.emitEvent(pod: pod, reason: "Started", message: "Pod VM started", eventType: "Normal") }
        try await updatePodStatus(pod: pod, runtimeStatus: status)

        // probe を開始する。ExecRunner がなければ probe は実行しない。
        if let runner = execRunner, let usablePodIP = status.podIP {
            await startProbes(pod: pod, podUID: uid, podIP: usablePodIP, execRunner: runner)
        }
    }

    // MARK: - Probe management

    private func startProbes(
        pod: core.v1.Pod,
        podUID: String,
        podIP: String,
        execRunner: any ExecRunner
    ) async {
        // readiness がある場合は「未確認=NotReady」として初期化する
        let containers = pod.spec?.containers ?? []
        var readinessInit: [String: Bool] = [:]
        for c in containers {
            if c.readinessProbe != nil {
                readinessInit[c.name] = false
            }
        }
        if !readinessInit.isEmpty {
            containerReadiness[podUID] = readinessInit
        }

        let restarter = self.restarter
        let log = self.logger
        let podRef = pod

        await probeController.startProbes(
            for: pod,
            podUID: podUID,
            podIP: podIP,
            execRunner: execRunner,
            restarter: restarter,
            readinessCallback: { [weak self] uid, containerName, ready in
                guard let self else { return }
                await self.handleReadinessChange(pod: podRef, podUID: uid,
                                                 containerName: containerName, ready: ready, logger: log)
            },
            logger: log
        )
    }

    private func handleReadinessChange(
        pod: core.v1.Pod,
        podUID: String,
        containerName: String,
        ready: Bool,
        logger: Logger
    ) async {
        containerReadiness[podUID, default: [:]][containerName] = ready

        let allReady = containerReadiness[podUID]?.values.allSatisfy { $0 } ?? true
        logger.info("PodController: readiness changed",
                    metadata: ["uid": .string(podUID), "container": .string(containerName),
                               "ready": .stringConvertible(ready), "allReady": .stringConvertible(allReady)])

        // Pod status を更新して Ready condition を反映する
        guard let namespace = pod.metadata?.namespace,
              let apiserverName = apiserverPodName(for: pod) else { return }
        do {
            let currentPod = try await podClient.getPod(namespace: namespace, name: apiserverName)
            if let status = try await podRuntime.getPodStatus(uid: podUID) {
                // readiness を runtimeStatus に反映させた形で PUT する
                var adjustedStatus = status
                adjustedStatus = PodRuntimeStatus(
                    podUID: podUID,
                    phase: adjustedStatus.phase,
                    podIP: adjustedStatus.podIP,
                    containerStatuses: adjustedStatus.containerStatuses.map { cs in
                        ContainerRuntimeStatus(
                            name: cs.name,
                            ready: containerReadiness[podUID]?[cs.name] ?? cs.ready,
                            restartCount: cs.restartCount,
                            image: cs.image,
                            imageID: cs.imageID,
                            containerID: cs.containerID,
                            startedAt: cs.startedAt
                        )
                    },
                    initContainerStatuses: adjustedStatus.initContainerStatuses,
                    startTime: adjustedStatus.startTime
                )
                try await updatePodStatus(pod: currentPod, runtimeStatus: adjustedStatus)
            }
        } catch {
            logger.warning("PodController: readiness status update failed",
                           metadata: ["uid": .string(podUID), "error": .string("\(error)")])
        }
    }

    // MARK: - SA Token helpers

    /// Pod が serviceAccountToken projected volume ソースを持つか判定する。
    private func podNeedsServiceAccountToken(_ pod: core.v1.Pod) -> Bool {
        for vol in pod.spec?.volumes ?? [] {
            if let proj = vol.projected {
                for src in proj.sources ?? [] {
                    if src.serviceAccountToken != nil { return true }
                }
            }
        }
        return false
    }

    /// Pod の projected volumes から ServiceAccountToken の audience を収集する。
    ///
    /// audience が明示されていない場合は空文字 `""` を sentinel として使い、
    /// TokenManager に「apiserver のデフォルト audience を使う」ことを伝える。
    /// "kubernetes.io" を代入しないのは NodeRestriction が
    /// 「要求 audience ⊆ Pod volume 宣言 audience」を強制するため(M12 修正)。
    private func collectSATokenAudiences(_ pod: core.v1.Pod) -> [String] {
        var audiences: [String] = []
        for vol in pod.spec?.volumes ?? [] {
            if let proj = vol.projected {
                for src in proj.sources ?? [] {
                    if let sat = src.serviceAccountToken {
                        // audience 未指定のとき "kubernetes.io" を代入しない。
                        // 空文字 "" を sentinel にして TokenRequest の audiences フィールドを省略させる。
                        audiences.append(sat.audience ?? "")
                    }
                }
            }
        }
        // volumes が空 / projected がない場合でもデフォルト SA token を発行するため
        // sentinel "" を返す(TokenRequest は audiences 省略 → apiserver デフォルト適用)。
        return audiences.isEmpty ? [""] : audiences
    }

    private func stopPodGracefully(pod: core.v1.Pod, gracePeriod: Duration) async throws {
        guard let uid = pod.metadata?.uid,
              let namespace = pod.metadata?.namespace,
              let name = pod.metadata?.name else { return }

        // probe を停止する
        await probeController.stopProbes(podUID: uid)
        containerReadiness.removeValue(forKey: uid)

        // TokenManager を停止する
        tokenManagerTasks[uid]?.cancel()
        tokenManagerTasks.removeValue(forKey: uid)

        try await emitEvent(pod: pod, reason: "Killing",
                            message: "Stopping pod with grace period \(gracePeriod)",
                            eventType: "Normal")
        do {
            try await podRuntime.stopPod(uid: uid, gracePeriod: gracePeriod)
        } catch PodRuntimeError.podNotFound {
            // 既に停止済みなので無視
        }
        // VM 停止完了後に status を Succeeded に更新する。
        let succeeded = PodRuntimeStatus(
            podUID: uid,
            phase: "Succeeded",
            podIP: nil,
            containerStatuses: [],
            startTime: nil
        )
        try await updatePodStatus(pod: pod, runtimeStatus: succeeded)
        // kube-apiserver に Pod の削除を完了させる。
        // virtual kubelet は stopPod 完了後に Pod を自分で DELETE することで
        // kube-apiserver が Pod オブジェクトを削除する。
        // (phase: Succeeded の PUT だけでは kube-apiserver は Pod を自動削除しない)
        do {
            try await podClient.deletePod(namespace: namespace, name: name)
            logger.info("PodController: pod deleted from apiserver",
                        metadata: ["namespace": .string(namespace), "name": .string(name)])
        } catch {
            logger.warning("PodController: pod delete from apiserver failed",
                           metadata: ["namespace": .string(namespace), "name": .string(name),
                                      "error": .string("\(error)")])
        }
    }

    // MARK: - Pod status PUT

    /// Pod status を raw JSON PUT で更新する。409 conflict は 5 回リトライ。
    private func updatePodStatus(pod: core.v1.Pod, runtimeStatus: PodRuntimeStatus) async throws {
        guard let namespace = pod.metadata?.namespace,
              let apiserverName = apiserverPodName(for: pod) else { return }

        let path = "/api/v1/namespaces/\(namespace)/pods/\(apiserverName)/status"
        let maxRetries = 5
        for attempt in 1...maxRetries {
            let current: core.v1.Pod
            do {
                current = try await podClient.getPod(namespace: namespace, name: apiserverName)
            } catch {
                logger.warning("PodController: getPod failed for status update",
                               metadata: ["error": .string("\(error)")])
                return
            }
            guard let rv = current.metadata?.resourceVersion else { return }

            let body = try buildPodStatusBody(pod: current, runtimeStatus: runtimeStatus, resourceVersion: rv)
            let resp = try await rawRestClient.put(path: path, body: body)
            if resp.statusCode == 409 {
                if attempt < maxRetries { continue }
                throw PodControllerError.podStatusPutFailed(statusCode: 409)
            }
            guard (200..<300).contains(resp.statusCode) else {
                let bodyStr = resp.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                logger.error("PodController: Pod status PUT failed",
                             metadata: ["statusCode": .stringConvertible(resp.statusCode),
                                        "body": .string(bodyStr)])
                throw PodControllerError.podStatusPutFailed(statusCode: resp.statusCode)
            }
            logger.debug("PodController: Pod status updated",
                         metadata: ["namespace": .string(namespace), "name": .string(apiserverName),
                                    "phase": .string(runtimeStatus.phase)])
            return
        }
    }

    private func failPod(pod: core.v1.Pod, reason: String) async throws {
        let failed = PodRuntimeStatus(
            podUID: pod.metadata?.uid ?? "",
            phase: "Failed",
            podIP: nil,
            containerStatuses: [],
            startTime: Date()
        )
        try await updatePodStatus(pod: pod, runtimeStatus: failed)
    }

    private func buildPodStatusBody(pod: core.v1.Pod, runtimeStatus: PodRuntimeStatus, resourceVersion: String) throws -> Data {
        let namespace = pod.metadata?.namespace ?? "default"
        let name = pod.metadata?.name ?? ""
        let now = iso8601String(Date())

        func buildContainerStatusEntry(_ cs: ContainerRuntimeStatus) -> [String: Any] {
            var stateDict: [String: Any] = [:]
            // state(running/waiting/terminated)は readiness とは独立。
            // readiness probe 失敗中でもコンテナは「走っている」ので state.running のまま、
            // ready フィールドだけ false にする(K8s と同じ)。terminated を一度 PUT すると
            // apiserver が non-terminated への遷移を拒否する(HTTP 422)ため特に重要。
            if runtimeStatus.phase == "Running", let startedAt = cs.startedAt {
                stateDict["running"] = ["startedAt": iso8601String(startedAt)] as [String: Any]
            } else if cs.lastExitCode != nil, cs.startedAt == nil {
                // 再起動の合間(未起動 + 前回終了情報あり)= CrashLoopBackOff 待機中
                stateDict["waiting"] = [
                    "reason": "CrashLoopBackOff",
                    "message": "back-off restarting failed container",
                ] as [String: Any]
            } else {
                stateDict["terminated"] = [
                    "exitCode": 0,
                    "reason": "Completed",
                ] as [String: Any]
            }
            var entry: [String: Any] = [
                "name": cs.name,
                "ready": cs.ready,
                "restartCount": Int(cs.restartCount),
                "image": cs.image,
                "imageID": cs.imageID,
                "containerID": cs.containerID,
                "state": stateDict,
            ]
            // lastState.terminated: 再起動後のみ前インスタンスの終了情報を付加する
            if let exitCode = cs.lastExitCode {
                var lastTerminated: [String: Any] = ["exitCode": Int(exitCode), "reason": "Error"]
                if let finishedAt = cs.lastFinishedAt {
                    lastTerminated["finishedAt"] = iso8601String(finishedAt)
                }
                entry["lastState"] = ["terminated": lastTerminated] as [String: Any]
            }
            return entry
        }

        let containerStatuses = runtimeStatus.containerStatuses.map(buildContainerStatusEntry)
        let initContainerStatuses = runtimeStatus.initContainerStatuses.map(buildContainerStatusEntry)

        var statusDict: [String: Any] = [
            "phase": runtimeStatus.phase,
            "containerStatuses": containerStatuses,
        ]
        if !initContainerStatuses.isEmpty {
            statusDict["initContainerStatuses"] = initContainerStatuses
        }
        if let podIP = runtimeStatus.podIP {
            statusDict["podIP"] = podIP
            statusDict["podIPs"] = [["ip": podIP] as [String: Any]]
        }
        if let startTime = runtimeStatus.startTime {
            statusDict["startTime"] = iso8601String(startTime)
        }

        // conditions
        // readiness probe がある場合は containerReadiness で判定する。
        // probe がない(containerReadiness[uid] == nil)場合は phase だけで判定する。
        let uid = runtimeStatus.podUID
        let isRunning = runtimeStatus.phase == "Running"
        let containersReady: Bool
        if let readiness = containerReadiness[uid] {
            // readiness probe が設定されているコンテナが全て ready かつ Running
            containersReady = isRunning && readiness.values.allSatisfy { $0 }
        } else {
            containersReady = isRunning
        }
        statusDict["conditions"] = [
            ["type": "Ready", "status": containersReady ? "True" : "False",
             "lastTransitionTime": now] as [String: Any],
            ["type": "ContainersReady", "status": containersReady ? "True" : "False",
             "lastTransitionTime": now] as [String: Any],
            ["type": "Initialized", "status": "True", "lastTransitionTime": now] as [String: Any],
            ["type": "PodScheduled", "status": "True", "lastTransitionTime": now] as [String: Any],
        ]

        // /status サブリソースへの PUT でも metadata の labels/annotations は body の値で
        // 上書きされる(K8s PrepareForUpdate の挙動)。
        // labels が欠落すると Service selector がマッチせず endpoint に追加されない。
        // real kubelet と同様に既存 labels/annotations を metadata に含める。
        var metadata: [String: Any] = [
            "name": name,
            "namespace": namespace,
            "resourceVersion": resourceVersion,
        ]
        if let labels = pod.metadata?.labels, !labels.isEmpty {
            metadata["labels"] = labels as [String: String]
        }
        if let annotations = pod.metadata?.annotations, !annotations.isEmpty {
            metadata["annotations"] = annotations as [String: String]
        }

        let body: [String: Any] = [
            "apiVersion": "v1",
            "kind": "Pod",
            "metadata": metadata,
            "status": statusDict,
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }

    // MARK: - Event emit

    func emitEvent(pod: core.v1.Pod, reason: String, message: String, eventType: String) async throws {
        let namespace = pod.metadata?.namespace ?? "default"
        let podName = pod.metadata?.name ?? ""
        let uid = pod.metadata?.uid ?? ""
        let now = Date()

        // K8s 慣例: metadata.name = "<involvedObject.name>.<16進ミリ秒タイムスタンプ>"
        let eventName = "\(podName).\(String(UInt64(now.timeIntervalSince1970 * 1000), radix: 16))"
        let nowStr = iso8601String(now)

        // SwiftkubeClient の create は内部バリデーションが metadata.name を要求するが
        // 実際の HTTP リクエスト構築時に弾かれる(M3 から全件 badRequest)。
        // Node status PUT と同じく rawRestClient で直接 POST する。
        //
        // eventTime は MicroTime 型(マイクロ秒 6 桁 .000000Z 必須)で、
        // iso8601String が返す秒精度 "...Z" を送ると API が 400 を返す(M1 Lease で同問題)。
        // firstTimestamp/lastTimestamp は Time 型(秒精度)なので iso8601String のままで OK。
        // eventTime は optional なので省略する。
        let body: [String: Any] = [
            "apiVersion": "v1",
            "kind": "Event",
            "metadata": [
                "name": eventName,
                "namespace": namespace,
            ] as [String: Any],
            "action": reason,
            "count": 1,
            "firstTimestamp": nowStr,
            "involvedObject": [
                "apiVersion": "v1",
                "kind": "Pod",
                "name": podName,
                "namespace": namespace,
                "uid": uid,
            ] as [String: Any],
            "lastTimestamp": nowStr,
            "message": message,
            "reason": reason,
            "reportingComponent": "kanata",
            "reportingInstance": config.nodeName,
            "source": [
                "component": "kanata",
                "host": config.nodeName,
            ] as [String: Any],
            "type": eventType,
        ]

        do {
            let data = try JSONSerialization.data(withJSONObject: body)
            let path = "/api/v1/namespaces/\(namespace)/events"
            let resp = try await rawRestClient.post(path: path, body: data)
            guard (200..<300).contains(resp.statusCode) else {
                let bodyStr = resp.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                logger.warning("PodController: event emit failed",
                               metadata: ["reason": .string(reason),
                                          "statusCode": .stringConvertible(resp.statusCode),
                                          "body": .string(bodyStr)])
                return
            }
            logger.debug("PodController: event emitted",
                         metadata: ["reason": .string(reason), "pod": .string(podName)])
        } catch {
            logger.warning("PodController: event emit error",
                           metadata: ["reason": .string(reason), "error": .string("\(error)")])
        }
    }

    // MARK: - Unsupported field validation

    /// README §スコープ外 の非対応フィールドを検出する。
    /// 問題があれば理由文字列、なければ nil を返す。
    func validatePodSpec(_ pod: core.v1.Pod) -> String? {
        guard let spec = pod.spec else { return nil }

        // static pod (kubeadm 準拠 CP) は hostNetwork:true と hostPath(PKI マウント)を持つ。
        // これらは CP として必要な構成なのでバリデーションを通す。
        // 通常 Pod では従来どおり Failed のまま(回帰防止)。
        let isStaticPod = pod.metadata?.annotations?["kanata.io/static-pod"] == "true"

        // hostNetwork / hostPID / hostIPC
        if spec.hostNetwork == true && !isStaticPod { return "hostNetwork is not supported" }
        if spec.hostPID == true { return "hostPID is not supported" }
        if spec.hostIPC == true { return "hostIPC is not supported" }

        // コンテナ単位の非対応フィールド
        for c in spec.containers + (spec.initContainers ?? []) {
            if let sc = c.securityContext {
                if sc.privileged == true {
                    return "privileged container '\(c.name)' is not supported"
                }
                if !(sc.capabilities?.add?.isEmpty ?? true) {
                    return "capabilities.add in container '\(c.name)' is not supported"
                }
                if sc.seccompProfile != nil {
                    return "seccompProfile in container '\(c.name)' is not supported"
                }
                if sc.seLinuxOptions != nil {
                    return "seLinuxOptions in container '\(c.name)' is not supported"
                }
            }
            // hostPath ボリューム。static pod(PKI マウント等)では許可する。
            if !isStaticPod {
                for vm in c.volumeMounts ?? [] {
                    let volName = vm.name
                    if let vol = spec.volumes?.first(where: { $0.name == volName }),
                       vol.hostPath != nil {
                        return "hostPath volume '\(volName)' in container '\(c.name)' is not supported"
                    }
                }
            }
        }

        // Pod レベルの securityContext
        if let psc = spec.securityContext {
            if psc.seccompProfile != nil { return "pod seccompProfile is not supported" }
            if psc.seLinuxOptions != nil { return "pod seLinuxOptions is not supported" }
        }

        return nil
    }

    // MARK: - Helpers

    /// pod が apiserver 上で登録されている名前を返す。
    /// static pod(annotation kanata.io/static-pod == "true")は mirror pod 名
    /// `<staticPodName>-<nodeName>`、それ以外はローカル名そのまま。
    ///
    /// 冪等性: 名前が既に `-<nodeName>` で終わっている場合は再付与しない。
    /// これにより handleReadinessChange が getPod で取得した mirror pod を
    /// updatePodStatus に渡しても二重接尾辞が付かない。
    func apiserverPodName(for pod: core.v1.Pod) -> String? {
        guard let name = pod.metadata?.name else { return nil }
        let isStatic = pod.metadata?.annotations?["kanata.io/static-pod"] == "true"
        guard isStatic else { return name }
        // 既に mirror 名(末尾が -<nodeName>)なら冪等にそのまま返す
        let suffix = "-\(config.nodeName)"
        if name.hasSuffix(suffix) { return name }
        return StaticPodSource.mirrorPodName(staticPodName: name, nodeName: config.nodeName)
    }

    private func iso8601String(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02dZ",
                      c.year ?? 0, c.month ?? 0, c.day ?? 0,
                      c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }
}

// MARK: - PodControllerError

public enum PodControllerError: Error, CustomStringConvertible {
    case podStatusPutFailed(statusCode: Int)

    public var description: String {
        switch self {
        case .podStatusPutFailed(let code):
            return "Pod status PUT failed with HTTP \(code)"
        }
    }
}
