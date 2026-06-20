import Foundation
import KanataCore
import Logging
import SwiftkubeClient
import SwiftkubeModel

// MARK: - WatchEvent (informer 内部)

/// informer がワークキューに積むイベント種別。
enum PodWatchEvent: Sendable {
    case added(core.v1.Pod)
    case modified(core.v1.Pod)
    case deleted(core.v1.Pod)
}

// MARK: - K8sPodClient

/// SwiftkubeClient の Pod 操作を抽象化するプロトコル。テスト用の FakePodClient と実 KubernetesClient の両方に適用。
public protocol K8sPodClient: Sendable {
    func listPods(nodeName: String) async throws -> (pods: [core.v1.Pod], resourceVersion: String)
    /// watch イベントのストリームを返す。呼び出し元がタスクキャンセルを発行するまで流れ続ける。
    /// 410 Gone などの ERROR は `PodClientWatchError` として throw する。
    func watchPods(nodeName: String, resourceVersion: String) async throws -> AsyncThrowingStream<PodClientWatchEvent, Error>
    func getPod(namespace: String, name: String) async throws -> core.v1.Pod
    /// Pod を削除する。virtual kubelet が stopPod 完了後に呼び、Pod を kube-apiserver から削除する。
    /// 404 は無視してよい (既に削除済みの場合)。
    func deletePod(namespace: String, name: String) async throws
}

/// informer が watch ストリームから受け取るイベント。
public enum PodClientWatchEvent: Sendable {
    case added(core.v1.Pod)
    case modified(core.v1.Pod)
    case deleted(core.v1.Pod)
    /// ERROR イベント(410 Gone 等)。relist が必要。
    case error(Int32)
}

// MARK: - KubernetesClient adapter

extension KubernetesClient: K8sPodClient {
    public func listPods(nodeName: String) async throws -> (pods: [core.v1.Pod], resourceVersion: String) {
        let list = try await pods.list(
            in: .allNamespaces,
            options: [.fieldSelector(.eq(["spec.nodeName": nodeName]))]
        )
        let rv = list.metadata?.resourceVersion ?? ""
        return (list.items, rv)
    }

    public func watchPods(nodeName: String, resourceVersion: String) async throws -> AsyncThrowingStream<PodClientWatchEvent, Error> {
        let task = try await pods.watch(
            in: .allNamespaces,
            options: [
                .fieldSelector(.eq(["spec.nodeName": nodeName])),
                .resourceVersion(resourceVersion),
            ],
            retryStrategy: .never
        )
        let rawStream = await task.start()
        return AsyncThrowingStream { continuation in
            Task {
                do {
                    for try await event in rawStream {
                        switch event.type {
                        case .added:
                            continuation.yield(.added(event.resource))
                        case .modified:
                            continuation.yield(.modified(event.resource))
                        case .deleted:
                            continuation.yield(.deleted(event.resource))
                        case .error:
                            let code = event.resource.metadata.flatMap { _ in Int32(410) } ?? 410
                            continuation.yield(.error(code))
                            continuation.finish()
                            return
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
                await task.cancel()
            }
        }
    }

    public func getPod(namespace: String, name: String) async throws -> core.v1.Pod {
        try await namespaceScoped(for: core.v1.Pod.self).get(in: .namespace(namespace), name: name)
    }

    public func deletePod(namespace: String, name: String) async throws {
        do {
            // gracePeriodSeconds=0 で即時削除する。
            // デフォルト grace を使うと kube-apiserver が再度 Terminating 待ちになる。
            try await namespaceScoped(for: core.v1.Pod.self).delete(
                inNamespace: .namespace(namespace),
                name: name,
                options: meta.v1.DeleteOptions(gracePeriodSeconds: 0)
            )
        } catch let error as SwiftkubeClientError {
            // 404 は無視 (Pod が既に削除済みの場合)
            if case .statusError(let status) = error, status.code == 404 { return }
            throw error
        }
    }
}

// MARK: - PodInformer

/// `spec.nodeName` で絞り込んだ Pod の list+watch informer。
///
/// - ローカルキャッシュ(UID → Pod)と resourceVersion を管理する
/// - watch が切れたら自動的に relist → watch を再開する
/// - `ERROR` イベント(410 Gone を含む)は relist でリセットする
/// - 5 分間隔の full resync でキャッシュと API サーバを突合し、差分イベントを生成する
actor PodInformer {
    private let podClient: any K8sPodClient
    private let nodeName: String
    private let logger: Logger

    /// キャッシュ: UID → Pod
    private var cache: [String: core.v1.Pod] = [:]
    /// 現在の resourceVersion
    private var resourceVersion: String = ""

    /// 5 分間隔の full resync
    private let resyncInterval: Duration = .seconds(300)

    /// イベントをワークキューへ送るチャンネル
    private let eventContinuation: AsyncStream<PodWatchEvent>.Continuation

    init(
        podClient: any K8sPodClient,
        nodeName: String,
        logger: Logger,
        eventContinuation: AsyncStream<PodWatchEvent>.Continuation
    ) {
        self.podClient = podClient
        self.nodeName = nodeName
        self.logger = logger
        self.eventContinuation = eventContinuation
    }

    // MARK: - Public API

    /// informer を起動する。タスクキャンセルで停止。
    func run() async {
        let baseDelay: Double = 5
        let maxDelay: Double = 30
        var failures = 0
        while !Task.isCancelled {
            do {
                try await runOnce()
                // runOnce が正常終了(watch が切れて relist が必要な場合でも
                // runOnce はエラーなしで終わることがある)したら連続失敗をリセット
                failures = 0
            } catch {
                if Task.isCancelled { break }
                failures += 1
                let delay = min(baseDelay * pow(2.0, Double(failures - 1)), maxDelay)
                let delayInt = Int(delay)
                logger.warning("PodInformer error; restarting in \(delayInt)s",
                               metadata: ["error": .string("\(error)"), "failures": .stringConvertible(failures)])
                try? await Task.sleep(for: .seconds(delayInt))
            }
        }
        logger.debug("PodInformer stopped")
    }

    /// キャッシュのスナップショットを返す(reconcile ループが参照する)。
    func snapshot() -> [String: core.v1.Pod] {
        cache
    }

    // MARK: - Private

    /// 1 サイクル: relist → watch ループ + resync タイマー。
    private func runOnce() async throws {
        // 1. full list でキャッシュを初期化
        try await relist()

        // 2. watch と resync を並行実行。どちらかが終了/失敗したら全体を再開する
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [self] in
                try await self.runWatchLoop()
            }
            group.addTask { [self] in
                try await self.runResyncLoop()
            }
            // どちらかが終了/失敗したら両方キャンセルして呼び出し元に制御を戻す
            do {
                try await group.next()
                group.cancelAll()
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    /// full list でキャッシュを構築し、削除済みオブジェクトの `deleted` イベントを生成する。
    private func relist() async throws {
        logger.debug("PodInformer: relist", metadata: ["node": .string(nodeName)])
        let (pods, rv) = try await podClient.listPods(nodeName: nodeName)

        let newCache = Dictionary(uniqueKeysWithValues: pods.compactMap { pod -> (String, core.v1.Pod)? in
            guard let uid = pod.metadata?.uid else { return nil }
            return (uid, pod)
        })

        // relist 前に存在して、relist 後に消えたオブジェクト → deleted
        for (uid, old) in cache where newCache[uid] == nil {
            logger.debug("PodInformer: deleted(relist)", metadata: ["uid": .string(uid)])
            eventContinuation.yield(.deleted(old))
        }
        // 新たに現れたもの → added; resourceVersion が変化したもの → modified
        for (uid, new) in newCache {
            if let old = cache[uid] {
                if (old.metadata?.resourceVersion ?? "") != (new.metadata?.resourceVersion ?? "") {
                    eventContinuation.yield(.modified(new))
                }
            } else {
                eventContinuation.yield(.added(new))
            }
        }

        cache = newCache
        resourceVersion = rv
        logger.debug("PodInformer: relist done",
                     metadata: ["count": .stringConvertible(cache.count), "rv": .string(rv)])
    }

    /// watch ループ。410 Gone や ERROR イベントで throw して relist を促す。
    private func runWatchLoop() async throws {
        logger.debug("PodInformer: starting watch", metadata: ["rv": .string(resourceVersion)])
        let stream = try await podClient.watchPods(nodeName: nodeName, resourceVersion: resourceVersion)
        for try await event in stream {
            try Task.checkCancellation()
            switch event {
            case .added(let pod):
                handleAdded(pod)
            case .modified(let pod):
                handleModified(pod)
            case .deleted(let pod):
                handleDeleted(pod)
            case .error(let code):
                // ERROR イベント(410 Gone を含む) → relist が必要
                logger.info("PodInformer: watch ERROR event, forcing relist",
                            metadata: ["code": .stringConvertible(code)])
                throw PodInformerError.watchError
            }
        }
        // watch ストリームが EOF → 再接続のため throw
        throw PodInformerError.watchEnded
    }

    /// 5 分間隔の resync ループ。
    private func runResyncLoop() async throws {
        while !Task.isCancelled {
            try await Task.sleep(for: resyncInterval)
            try Task.checkCancellation()
            logger.debug("PodInformer: resync")
            try await relist()
        }
    }

    private func handleAdded(_ pod: core.v1.Pod) {
        guard let uid = pod.metadata?.uid else { return }
        cache[uid] = pod
        if let rv = pod.metadata?.resourceVersion { resourceVersion = rv }
        eventContinuation.yield(.added(pod))
    }

    private func handleModified(_ pod: core.v1.Pod) {
        guard let uid = pod.metadata?.uid else { return }
        cache[uid] = pod
        if let rv = pod.metadata?.resourceVersion { resourceVersion = rv }
        eventContinuation.yield(.modified(pod))
    }

    private func handleDeleted(_ pod: core.v1.Pod) {
        guard let uid = pod.metadata?.uid else { return }
        cache.removeValue(forKey: uid)
        if let rv = pod.metadata?.resourceVersion { resourceVersion = rv }
        eventContinuation.yield(.deleted(pod))
    }
}

// MARK: - PodInformerError

enum PodInformerError: Error {
    case watchError
    case watchEnded
}
