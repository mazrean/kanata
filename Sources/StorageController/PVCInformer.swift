import Foundation
import Logging
import SwiftkubeClient
import SwiftkubeModel

// MARK: - PVCWatchEvent

/// Events enqueued into the work queue by the PVC informer.
enum PVCWatchEvent: Sendable {
    case added(core.v1.PersistentVolumeClaim)
    case modified(core.v1.PersistentVolumeClaim)
    case deleted(core.v1.PersistentVolumeClaim)
}

// MARK: - K8sPVCClient

/// Protocol abstracting PersistentVolumeClaim operations via SwiftkubeClient.
/// Applied to both the test FakePVCClient and the real KubernetesClient.
public protocol K8sPVCClient: Sendable {
    /// Lists all PVCs across all namespaces.
    func listPVCs() async throws -> (pvcs: [core.v1.PersistentVolumeClaim], resourceVersion: String)
    /// Returns a stream of watch events that continues until the caller cancels the task.
    func watchPVCs(resourceVersion: String) async throws -> AsyncThrowingStream<PVCClientWatchEvent, Error>
}

/// Events received by the informer from the watch stream.
public enum PVCClientWatchEvent: Sendable {
    case added(core.v1.PersistentVolumeClaim)
    case modified(core.v1.PersistentVolumeClaim)
    case deleted(core.v1.PersistentVolumeClaim)
    /// ERROR event (e.g. 410 Gone). A relist is required.
    case error(Int32)
}

// MARK: - KubernetesClient adapter

extension KubernetesClient: K8sPVCClient {
    public func listPVCs() async throws -> (pvcs: [core.v1.PersistentVolumeClaim], resourceVersion: String) {
        let list = try await persistentVolumeClaims.list(in: .allNamespaces)
        let rv = list.metadata?.resourceVersion ?? ""
        return (list.items, rv)
    }

    public func watchPVCs(resourceVersion: String) async throws -> AsyncThrowingStream<PVCClientWatchEvent, Error> {
        let task = try await persistentVolumeClaims.watch(
            in: .allNamespaces,
            options: [.resourceVersion(resourceVersion)],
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
                            continuation.yield(.error(410))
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
}

// MARK: - PVCInformer

/// list+watch informer for PersistentVolumeClaims across all namespaces.
///
/// - Manages a local cache (UID → PVC) and the resourceVersion.
/// - Automatically relists then resumes watching when the watch connection drops.
/// - Resets the cache on `ERROR` events (including 410 Gone) via relist.
/// - Performs a full resync every 5 minutes to reconcile the cache against the API server.
actor PVCInformer {
    private let pvcClient: any K8sPVCClient
    private let logger: Logger

    /// Cache: UID → PVC
    private var cache: [String: core.v1.PersistentVolumeClaim] = [:]
    /// Current resourceVersion
    private var resourceVersion: String = ""

    /// Full resync interval: 5 minutes
    private let resyncInterval: Duration = .seconds(300)

    /// Channel for sending events to the work queue
    private let eventContinuation: AsyncStream<PVCWatchEvent>.Continuation

    init(
        pvcClient: any K8sPVCClient,
        logger: Logger,
        eventContinuation: AsyncStream<PVCWatchEvent>.Continuation
    ) {
        self.pvcClient = pvcClient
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
                failures = 0
            } catch {
                if Task.isCancelled { break }
                failures += 1
                let delay = min(baseDelay * pow(2.0, Double(failures - 1)), maxDelay)
                let delayInt = Int(delay)
                logger.warning(
                    "PVCInformer error; restarting in \(delayInt)s",
                    metadata: ["error": .string("\(error)"), "failures": .stringConvertible(failures)])
                try? await Task.sleep(for: .seconds(delayInt))
            }
        }
        logger.debug("PVCInformer stopped")
    }

    /// Returns a snapshot of the cache.
    func snapshot() -> [String: core.v1.PersistentVolumeClaim] {
        cache
    }

    // MARK: - Private

    /// One cycle: relist → watch loop + resync timer.
    private func runOnce() async throws {
        try await relist()

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [self] in
                try await self.runWatchLoop()
            }
            group.addTask { [self] in
                try await self.runResyncLoop()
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

    /// Builds the cache from a full list, emitting delete events for objects no longer present.
    private func relist() async throws {
        logger.debug("PVCInformer: relist")
        let (pvcs, rv) = try await pvcClient.listPVCs()

        let newCache = Dictionary(
            uniqueKeysWithValues: pvcs.compactMap { pvc -> (String, core.v1.PersistentVolumeClaim)? in
                guard let uid = pvc.metadata?.uid else { return nil }
                return (uid, pvc)
            })

        // Objects present before relist but absent after → deleted
        for (uid, old) in cache where newCache[uid] == nil {
            logger.debug("PVCInformer: deleted(relist)", metadata: ["uid": .string(uid)])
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
            "PVCInformer: relist done",
            metadata: ["count": .stringConvertible(cache.count), "rv": .string(rv)])
    }

    /// Watch loop. Throws on 410 Gone or ERROR events to trigger a relist.
    private func runWatchLoop() async throws {
        logger.debug("PVCInformer: starting watch", metadata: ["rv": .string(resourceVersion)])
        let stream = try await pvcClient.watchPVCs(resourceVersion: resourceVersion)
        for try await event in stream {
            try Task.checkCancellation()
            switch event {
            case .added(let pvc):
                handleAdded(pvc)
            case .modified(let pvc):
                handleModified(pvc)
            case .deleted(let pvc):
                handleDeleted(pvc)
            case .error(let code):
                logger.info(
                    "PVCInformer: watch ERROR event, forcing relist",
                    metadata: ["code": .stringConvertible(code)])
                throw PVCInformerError.watchError
            }
        }
        // Watch stream reached EOF → throw to reconnect
        throw PVCInformerError.watchEnded
    }

    /// Resync loop running at 5-minute intervals.
    private func runResyncLoop() async throws {
        while !Task.isCancelled {
            try await Task.sleep(for: resyncInterval)
            try Task.checkCancellation()
            logger.debug("PVCInformer: resync")
            try await relist()
        }
    }

    private func handleAdded(_ pvc: core.v1.PersistentVolumeClaim) {
        guard let uid = pvc.metadata?.uid else { return }
        cache[uid] = pvc
        if let rv = pvc.metadata?.resourceVersion { resourceVersion = rv }
        eventContinuation.yield(.added(pvc))
    }

    private func handleModified(_ pvc: core.v1.PersistentVolumeClaim) {
        guard let uid = pvc.metadata?.uid else { return }
        cache[uid] = pvc
        if let rv = pvc.metadata?.resourceVersion { resourceVersion = rv }
        eventContinuation.yield(.modified(pvc))
    }

    private func handleDeleted(_ pvc: core.v1.PersistentVolumeClaim) {
        guard let uid = pvc.metadata?.uid else { return }
        cache.removeValue(forKey: uid)
        if let rv = pvc.metadata?.resourceVersion { resourceVersion = rv }
        eventContinuation.yield(.deleted(pvc))
    }
}

// MARK: - PVCInformerError

enum PVCInformerError: Error {
    case watchError
    case watchEnded
}
