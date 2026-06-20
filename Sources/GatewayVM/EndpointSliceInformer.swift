import Foundation
import KanataCore
import Logging

// MARK: - EndpointSliceWatchEvent

enum EndpointSliceWatchEvent: Sendable {
    case added(RawEndpointSlice)
    case modified(RawEndpointSlice)
    case deleted(RawEndpointSlice)
}

// MARK: - K8sEndpointSliceClient

/// EndpointSlice の list 操作を抽象化するプロトコル。
/// SwiftkubeModel の EndpointSlice デコードバグを回避するため、
/// 生 JSON から RawEndpointSlice へのデコードに特化した設計。
public protocol K8sEndpointSliceClient: Sendable {
    func listEndpointSlices() async throws -> (slices: [RawEndpointSlice], resourceVersion: String)
}

// MARK: - RawEndpointSliceClient

/// RawRestClient を使って `GET /apis/discovery.k8s.io/v1/endpointslices` を叩き、
/// 最小 struct RawEndpointSlice にデコードする実装。
/// SwiftkubeClient の typed API (discoveryV1.endpointSlices) はデコードエラーを起こすため使用しない。
public struct RawEndpointSliceClient: K8sEndpointSliceClient, Sendable {
    private let rawRestClient: any RawRestClient

    public init(rawRestClient: any RawRestClient) {
        self.rawRestClient = rawRestClient
    }

    public func listEndpointSlices() async throws -> (slices: [RawEndpointSlice], resourceVersion: String) {
        let response = try await rawRestClient.get(path: "/apis/discovery.k8s.io/v1/endpointslices")
        guard response.statusCode == 200, let body = response.body else {
            throw EndpointSliceClientError.unexpectedStatus(response.statusCode)
        }
        let list = try JSONDecoder().decode(RawEndpointSliceList.self, from: body)
        return (list.items, list.metadata.resourceVersion ?? "")
    }
}

enum EndpointSliceClientError: Error {
    case unexpectedStatus(Int)
}

// MARK: - EndpointSliceInformer

/// クラスタ全体の EndpointSlice をポーリングで list する informer。
///
/// SwiftkubeClient の typed watch API は EndpointSlice のデコードに失敗するため、
/// RawRestClient で生 JSON を取得して最小 struct にデコードする方式を採用。
/// watch の代わりに pollInterval(デフォルト 10s)間隔で relist し、
/// キャッシュ差分からイベントを emit する。
///
/// e2e T4 は endpoint 削除後 10s 待つため、10s ポーリングでも許容範囲内。
/// ProxyReconciler の冪等スキップと組み合わせることで、ポーリング後に内容変化が
/// なければ gRPC exec は走らず apiserver 負荷を最小化できる。
///
/// TODO: 将来的には `?watch=true` ストリームを使った watch 化に移行することで
/// apiserver→etcd の LIST 負荷をさらに削減できる。現状は RawRestClient の
/// watch デコード問題があるため、ポーリング間隔の緩和で対応する。
actor EndpointSliceInformer {
    private let endpointSliceClient: any K8sEndpointSliceClient
    private let logger: Logger
    private let pollInterval: Duration

    private var cache: [String: RawEndpointSlice] = [:]   // uid → slice

    private let eventContinuation: AsyncStream<EndpointSliceWatchEvent>.Continuation

    init(
        endpointSliceClient: any K8sEndpointSliceClient,
        logger: Logger,
        eventContinuation: AsyncStream<EndpointSliceWatchEvent>.Continuation,
        pollInterval: Duration = .seconds(10)
    ) {
        self.endpointSliceClient = endpointSliceClient
        self.logger = logger
        self.eventContinuation = eventContinuation
        self.pollInterval = pollInterval
    }

    // MARK: - Public API

    func run() async {
        let baseDelay: Double = 5
        let maxDelay: Double = 30
        var failures = 0
        while !Task.isCancelled {
            do {
                try await poll()
                // list 成功 → 連続失敗カウントをリセットし、通常の pollInterval で待機
                failures = 0
                try? await Task.sleep(for: pollInterval)
            } catch {
                if Task.isCancelled { break }
                // list 連続エラー時のみ backoff を適用。正常ポーリング間隔(pollInterval)は変えない
                failures += 1
                let delay = min(baseDelay * pow(2.0, Double(failures - 1)), maxDelay)
                let delayInt = Int(delay)
                logger.warning("EndpointSliceInformer error; retrying in \(delayInt)s",
                               metadata: ["error": .string("\(error)"), "failures": .stringConvertible(failures)])
                try? await Task.sleep(for: .seconds(delayInt))
            }
        }
        logger.debug("EndpointSliceInformer stopped")
    }

    func snapshot() -> [String: RawEndpointSlice] {
        cache
    }

    // MARK: - Private

    private func poll() async throws {
        let (slices, _) = try await endpointSliceClient.listEndpointSlices()

        let newCache = Dictionary(
            uniqueKeysWithValues: slices.compactMap { slice -> (String, RawEndpointSlice)? in
                guard let uid = slice.metadata.uid else { return nil }
                return (uid, slice)
            }
        )

        // 削除検知
        for (uid, old) in cache where newCache[uid] == nil {
            logger.debug("EndpointSliceInformer: deleted", metadata: ["uid": .string(uid)])
            eventContinuation.yield(.deleted(old))
        }

        // 追加・変更検知
        // resourceVersion は null/欠落のケースがあるため、内容全体の Equatable 比較を使う。
        // これにより endpoint 数変化(0→N)を確実に検知できる。
        for (uid, new) in newCache {
            if let old = cache[uid] {
                if old != new {
                    let epCount = new.endpoints.count
                    logger.debug("EndpointSliceInformer: modified",
                                 metadata: ["uid": .string(uid), "endpoints": .stringConvertible(epCount)])
                    eventContinuation.yield(.modified(new))
                }
            } else {
                logger.debug("EndpointSliceInformer: added",
                             metadata: ["uid": .string(uid)])
                eventContinuation.yield(.added(new))
            }
        }

        cache = newCache
        logger.debug("EndpointSliceInformer: poll done",
                     metadata: ["count": .stringConvertible(cache.count)])
    }
}
