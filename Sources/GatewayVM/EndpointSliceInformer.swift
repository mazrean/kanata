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

/// Protocol abstracting the EndpointSlice list operation.
/// Designed specifically to decode raw JSON into RawEndpointSlice in order to
/// work around a decoding bug in SwiftkubeModel's EndpointSlice.
public protocol K8sEndpointSliceClient: Sendable {
    func listEndpointSlices() async throws -> (slices: [RawEndpointSlice], resourceVersion: String)
}

// MARK: - RawEndpointSliceClient

/// Implementation that calls `GET /apis/discovery.k8s.io/v1/endpointslices` via RawRestClient
/// and decodes the response into the minimal struct RawEndpointSlice.
/// SwiftkubeClient's typed API (discoveryV1.endpointSlices) causes decoding errors and is not used.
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

/// Informer that lists all cluster EndpointSlices via polling.
///
/// Because SwiftkubeClient's typed watch API fails to decode EndpointSlices,
/// this implementation fetches raw JSON via RawRestClient and decodes it into a minimal struct.
/// Instead of watching, it relists on a pollInterval (default 3s) and emits events from cache diffs.
///
/// A 3s interval keeps DNAT rule convergence fast enough that the first ClusterIP request
/// after Service creation typically succeeds (10s caused first-request timeouts).
/// Combined with ProxyReconciler's idempotency skip, polls that produce no state change
/// do not trigger gRPC execs, minimizing apiserver load.
///
/// TODO: Migrate to a `?watch=true` stream in the future to further reduce LIST load on apiserver→etcd.
/// The current polling interval workaround is used because RawRestClient has watch decoding issues.
actor EndpointSliceInformer {
    private let endpointSliceClient: any K8sEndpointSliceClient
    private let logger: Logger
    private let pollInterval: Duration

    private var cache: [String: RawEndpointSlice] = [:]  // uid → slice

    private let eventContinuation: AsyncStream<EndpointSliceWatchEvent>.Continuation

    init(
        endpointSliceClient: any K8sEndpointSliceClient,
        logger: Logger,
        eventContinuation: AsyncStream<EndpointSliceWatchEvent>.Continuation,
        pollInterval: Duration = .seconds(3)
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
                // list succeeded → reset consecutive failure count and wait for the normal pollInterval
                failures = 0
                try? await Task.sleep(for: pollInterval)
            } catch {
                if Task.isCancelled { break }
                // Backoff is applied only on consecutive list errors; the normal polling interval (pollInterval) is unchanged.
                failures += 1
                let delay = min(baseDelay * pow(2.0, Double(failures - 1)), maxDelay)
                let delayInt = Int(delay)
                logger.warning(
                    "EndpointSliceInformer error; retrying in \(delayInt)s",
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

        let oldCache = cache
        cache = newCache

        // Detect deletions.
        for (uid, old) in oldCache where newCache[uid] == nil {
            logger.debug("EndpointSliceInformer: deleted", metadata: ["uid": .string(uid)])
            eventContinuation.yield(.deleted(old))
        }

        // Detect additions and modifications.
        // resourceVersion may be null or absent, so Equatable comparison over the full content is used.
        // This reliably detects endpoint count changes (0→N).
        for (uid, new) in newCache {
            if let old = oldCache[uid] {
                if old != new {
                    let epCount = new.endpoints.count
                    logger.debug(
                        "EndpointSliceInformer: modified",
                        metadata: ["uid": .string(uid), "endpoints": .stringConvertible(epCount)])
                    eventContinuation.yield(.modified(new))
                }
            } else {
                logger.debug(
                    "EndpointSliceInformer: added",
                    metadata: ["uid": .string(uid)])
                eventContinuation.yield(.added(new))
            }
        }

        logger.debug(
            "EndpointSliceInformer: poll done",
            metadata: ["count": .stringConvertible(cache.count)])
    }
}
