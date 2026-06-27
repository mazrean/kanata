import Foundation
import Logging
import SwiftkubeClient
import SwiftkubeModel

// MARK: - ServiceWatchEvent

enum ServiceWatchEvent: Sendable {
    case added(core.v1.Service)
    case modified(core.v1.Service)
    case deleted(core.v1.Service)
}

// MARK: - K8sServiceClient

/// Protocol abstracting SwiftkubeClient Service operations.
/// Applicable to both the test FakeServiceClient and the real KubernetesClient.
public protocol K8sServiceClient: Sendable {
    func listServices() async throws -> (services: [core.v1.Service], resourceVersion: String)
    func watchServices(resourceVersion: String) async throws -> AsyncThrowingStream<ServiceClientWatchEvent, Error>
}

/// Events received by the informer from the watch stream.
public enum ServiceClientWatchEvent: Sendable {
    case added(core.v1.Service)
    case modified(core.v1.Service)
    case deleted(core.v1.Service)
    case error(Int32)
}

// MARK: - KubernetesClient adapter

extension KubernetesClient: K8sServiceClient {
    public func listServices() async throws -> (services: [core.v1.Service], resourceVersion: String) {
        let list = try await services.list(in: .allNamespaces)
        let rv = list.metadata?.resourceVersion ?? ""
        return (list.items, rv)
    }

    public func watchServices(resourceVersion: String) async throws -> AsyncThrowingStream<ServiceClientWatchEvent, Error> {
        let task = try await services.watch(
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

// MARK: - ServiceInformer

/// Informer that list+watches all cluster Services.
///
/// - Maintains a local cache (UID → Service) and resourceVersion.
/// - Automatically relists and resumes watching when the watch connection drops.
/// - Resets via relist on `ERROR` events (including 410 Gone).
/// - Performs a full resync every 5 minutes, reconciling the cache against the API server
///   and emitting diff events.
actor ServiceInformer {
    private let serviceClient: any K8sServiceClient
    private let logger: Logger

    private var cache: [String: core.v1.Service] = [:]
    private var resourceVersion: String = ""

    private let resyncInterval: Duration = .seconds(300)
    private let eventContinuation: AsyncStream<ServiceWatchEvent>.Continuation

    init(
        serviceClient: any K8sServiceClient,
        logger: Logger,
        eventContinuation: AsyncStream<ServiceWatchEvent>.Continuation
    ) {
        self.serviceClient = serviceClient
        self.logger = logger
        self.eventContinuation = eventContinuation
    }

    // MARK: - Public API

    func run() async {
        let baseDelay: Double = 5
        let maxDelay: Double = 30
        var failures = 0
        while !Task.isCancelled {
            do {
                try await runOnce()
                // Reset consecutive failure count when runOnce exits normally.
                failures = 0
            } catch {
                if Task.isCancelled { break }
                failures += 1
                let delay = min(baseDelay * pow(2.0, Double(failures - 1)), maxDelay)
                let delayInt = Int(delay)
                logger.warning(
                    "ServiceInformer error; restarting in \(delayInt)s",
                    metadata: ["error": .string("\(error)"), "failures": .stringConvertible(failures)])
                try? await Task.sleep(for: .seconds(delayInt))
            }
        }
        logger.debug("ServiceInformer stopped")
    }

    func snapshot() -> [String: core.v1.Service] {
        cache
    }

    // MARK: - Private

    private func runOnce() async throws {
        try await relist()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [self] in try await self.runWatchLoop() }
            group.addTask { [self] in try await self.runResyncLoop() }
            do {
                try await group.next()
                group.cancelAll()
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    private func relist() async throws {
        logger.debug("ServiceInformer: relist")
        let (svcs, rv) = try await serviceClient.listServices()

        let newCache = Dictionary(
            uniqueKeysWithValues: svcs.compactMap { svc -> (String, core.v1.Service)? in
                guard let uid = svc.metadata?.uid else { return nil }
                return (uid, svc)
            })

        let oldCache = cache
        cache = newCache
        resourceVersion = rv

        for (uid, old) in oldCache where newCache[uid] == nil {
            logger.debug("ServiceInformer: deleted(relist)", metadata: ["uid": .string(uid)])
            eventContinuation.yield(.deleted(old))
        }
        for (uid, new) in newCache {
            if let old = oldCache[uid] {
                if (old.metadata?.resourceVersion ?? "") != (new.metadata?.resourceVersion ?? "") {
                    eventContinuation.yield(.modified(new))
                }
            } else {
                eventContinuation.yield(.added(new))
            }
        }

        logger.debug(
            "ServiceInformer: relist done",
            metadata: ["count": .stringConvertible(cache.count), "rv": .string(rv)])
    }

    private func runWatchLoop() async throws {
        logger.debug("ServiceInformer: starting watch", metadata: ["rv": .string(resourceVersion)])
        let stream = try await serviceClient.watchServices(resourceVersion: resourceVersion)
        for try await event in stream {
            try Task.checkCancellation()
            switch event {
            case .added(let svc):
                handleAdded(svc)
            case .modified(let svc):
                handleModified(svc)
            case .deleted(let svc):
                handleDeleted(svc)
            case .error(let code):
                logger.info(
                    "ServiceInformer: watch ERROR event, forcing relist",
                    metadata: ["code": .stringConvertible(code)])
                throw ServiceInformerError.watchError
            }
        }
        throw ServiceInformerError.watchEnded
    }

    private func runResyncLoop() async throws {
        while !Task.isCancelled {
            try await Task.sleep(for: resyncInterval)
            try Task.checkCancellation()
            logger.debug("ServiceInformer: resync")
            try await relist()
        }
    }

    private func handleAdded(_ svc: core.v1.Service) {
        guard let uid = svc.metadata?.uid else { return }
        cache[uid] = svc
        if let rv = svc.metadata?.resourceVersion { resourceVersion = rv }
        eventContinuation.yield(.added(svc))
    }

    private func handleModified(_ svc: core.v1.Service) {
        guard let uid = svc.metadata?.uid else { return }
        cache[uid] = svc
        if let rv = svc.metadata?.resourceVersion { resourceVersion = rv }
        eventContinuation.yield(.modified(svc))
    }

    private func handleDeleted(_ svc: core.v1.Service) {
        guard let uid = svc.metadata?.uid else { return }
        cache.removeValue(forKey: uid)
        if let rv = svc.metadata?.resourceVersion { resourceVersion = rv }
        eventContinuation.yield(.deleted(svc))
    }
}

// MARK: - ServiceInformerError

enum ServiceInformerError: Error {
    case watchError
    case watchEnded
}
