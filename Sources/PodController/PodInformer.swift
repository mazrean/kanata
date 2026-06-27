import Foundation
import KanataCore
import Logging
import SwiftkubeClient
import SwiftkubeModel

// MARK: - WatchEvent (informer internal)

/// Event types enqueued into the work queue by the informer.
enum PodWatchEvent: Sendable {
    case added(core.v1.Pod)
    case modified(core.v1.Pod)
    case deleted(core.v1.Pod)
}

// MARK: - K8sPodClient

/// Protocol abstracting Pod operations via SwiftkubeClient. Applied to both the test FakePodClient and the real KubernetesClient.
public protocol K8sPodClient: Sendable {
    func listPods(nodeName: String) async throws -> (pods: [core.v1.Pod], resourceVersion: String)
    /// Returns a stream of watch events that continues until the caller cancels the task.
    /// ERRORs such as 410 Gone are thrown as `PodClientWatchError`.
    func watchPods(nodeName: String, resourceVersion: String) async throws -> AsyncThrowingStream<PodClientWatchEvent, Error>
    func getPod(namespace: String, name: String) async throws -> core.v1.Pod
    /// Deletes a Pod. Called by the virtual kubelet after stopPod completes, to remove the Pod from kube-apiserver.
    /// 404 may be ignored (Pod already deleted).
    func deletePod(namespace: String, name: String) async throws
}

/// Events received by the informer from the watch stream.
public enum PodClientWatchEvent: Sendable {
    case added(core.v1.Pod)
    case modified(core.v1.Pod)
    case deleted(core.v1.Pod)
    /// ERROR event (e.g. 410 Gone). A relist is required.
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
            // Delete immediately with gracePeriodSeconds=0.
            // Using the default grace period causes kube-apiserver to enter Terminating again.
            try await namespaceScoped(for: core.v1.Pod.self).delete(
                inNamespace: .namespace(namespace),
                name: name,
                options: meta.v1.DeleteOptions(gracePeriodSeconds: 0)
            )
        } catch let error as SwiftkubeClientError {
            // Ignore 404 (Pod already deleted)
            if case .statusError(let status) = error, status.code == 404 { return }
            throw error
        }
    }
}

// MARK: - PodInformer

/// list+watch informer for Pods filtered by `spec.nodeName`.
///
/// - Manages a local cache (UID → Pod) and the resourceVersion
/// - Automatically relists then resumes watching when the watch connection drops
/// - Resets the cache on `ERROR` events (including 410 Gone) via relist
/// - Performs a full resync every 5 minutes to reconcile the cache against the API server and emit diff events
actor PodInformer {
    private let podClient: any K8sPodClient
    private let nodeName: String
    private let logger: Logger

    /// Cache: UID → Pod
    private var cache: [String: core.v1.Pod] = [:]
    /// Current resourceVersion
    private var resourceVersion: String = ""

    /// Full resync interval: 5 minutes
    private let resyncInterval: Duration = .seconds(300)

    /// Channel for sending events to the work queue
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

    /// Starts the informer. Stops on task cancellation.
    func run() async {
        let baseDelay: Double = 5
        let maxDelay: Double = 30
        var failures = 0
        while !Task.isCancelled {
            do {
                try await runOnce()
                // Reset consecutive failure count when runOnce exits cleanly
                // (runOnce can finish without error even when the watch drops and a relist is needed)
                failures = 0
            } catch {
                if Task.isCancelled { break }
                failures += 1
                let delay = min(baseDelay * pow(2.0, Double(failures - 1)), maxDelay)
                let delayInt = Int(delay)
                logger.warning(
                    "PodInformer error; restarting in \(delayInt)s",
                    metadata: ["error": .string("\(error)"), "failures": .stringConvertible(failures)])
                try? await Task.sleep(for: .seconds(delayInt))
            }
        }
        logger.debug("PodInformer stopped")
    }

    /// Returns a snapshot of the cache (referenced by the reconcile loop).
    func snapshot() -> [String: core.v1.Pod] {
        cache
    }

    // MARK: - Private

    /// One cycle: relist → watch loop + resync timer.
    private func runOnce() async throws {
        // 1. Initialize cache with a full list
        try await relist()

        // 2. Run watch and resync concurrently. If either finishes or fails, restart both.
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [self] in
                try await self.runWatchLoop()
            }
            group.addTask { [self] in
                try await self.runResyncLoop()
            }
            // If either finishes or fails, cancel both and return control to the caller
            do {
                try await group.next()
                group.cancelAll()
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    /// Builds the cache from a full list and generates `deleted` events for objects no longer present.
    private func relist() async throws {
        logger.debug("PodInformer: relist", metadata: ["node": .string(nodeName)])
        let (pods, rv) = try await podClient.listPods(nodeName: nodeName)

        let newCache = Dictionary(
            uniqueKeysWithValues: pods.compactMap { pod -> (String, core.v1.Pod)? in
                guard let uid = pod.metadata?.uid else { return nil }
                return (uid, pod)
            })

        // Objects present before relist but absent after → deleted
        for (uid, old) in cache where newCache[uid] == nil {
            logger.debug("PodInformer: deleted(relist)", metadata: ["uid": .string(uid)])
            eventContinuation.yield(.deleted(old))
        }
        // Newly appeared → added; resourceVersion changed → modified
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
        logger.debug(
            "PodInformer: relist done",
            metadata: ["count": .stringConvertible(cache.count), "rv": .string(rv)])
    }

    /// Watch loop. Throws on 410 Gone or ERROR events to trigger a relist.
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
                // ERROR event (including 410 Gone) → relist required
                logger.info(
                    "PodInformer: watch ERROR event, forcing relist",
                    metadata: ["code": .stringConvertible(code)])
                throw PodInformerError.watchError
            }
        }
        // Watch stream reached EOF → throw to reconnect
        throw PodInformerError.watchEnded
    }

    /// Resync loop running at 5-minute intervals.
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
