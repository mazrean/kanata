// Sources/GatewayVM/ServiceStatusReconciler.swift
//
// Cloud controller equivalent. Allocates VIPs for type=LoadBalancer Services
// and writes them back to status.loadBalancer.ingress.
//
// Responsibilities:
//   - Subscribe to events from ServiceInformer.
//   - When a LoadBalancer Service has an empty status.loadBalancer.ingress,
//     allocate an unused VIP from VIPAllocator.
//   - Write back to /api/v1/namespaces/<ns>/services/<name>/status
//     via strategic-merge-patch (NodeController pattern: retry on 409).
//   - Release the VIP back to the pool on Service deletion.
//   - Idempotently skip Services that already have a VIP (status.loadBalancer.ingress set).
//
// Out of scope:
//   - Assigning VIPs to gateway VMs (ip addr add) — handled by B1a (ProxyReconciler)
//   - nft DNAT rule generation — handled by ProxyReconciler
//
// See: docs/adr/ADR-0024-loadbalancer-vip.md (not yet created; implementation ahead of doc)

import Foundation
import KanataCore
import Logging
import SwiftkubeModel

// MARK: - ServiceStatusReconcilerError

enum ServiceStatusReconcilerError: Error, CustomStringConvertible {
    case vipPoolExhausted
    case missingResourceVersion(namespace: String, name: String)
    case patchFailed(namespace: String, name: String, statusCode: Int)

    var description: String {
        switch self {
        case .vipPoolExhausted:
            return "ServiceStatusReconciler: VIP pool exhausted"
        case .missingResourceVersion(let ns, let name):
            return "ServiceStatusReconciler: could not obtain resourceVersion (\(ns)/\(name))"
        case .patchFailed(let ns, let name, let code):
            return "ServiceStatusReconciler: status PATCH failed (\(ns)/\(name)) statusCode=\(code)"
        }
    }
}

// MARK: - ServiceStatusReconciler

/// Actor managing the LoadBalancer VIP lifecycle (cloud controller equivalent).
///
/// - Calling `run()` starts the ServiceInformer and performs event-driven VIP allocation/release.
/// - Startup is performed by the C1 (wiring) owner as: `Task { await reconciler.run() }`.
/// - `subnet`, `vipStart`, and `vipEnd` are accepted in init and forwarded to VIPAllocator.
///
/// ## status PATCH format
///
/// path: `GET /api/v1/namespaces/<ns>/services/<name>` → obtain resourceVersion
///       `PATCH /api/v1/namespaces/<ns>/services/<name>/status`
/// content-type: `application/strategic-merge-patch+json`
/// body:
/// ```json
/// {
///   "metadata": { "resourceVersion": "<rv>" },
///   "status": {
///     "loadBalancer": {
///       "ingress": [{ "ip": "<VIP>" }]
///     }
///   }
/// }
/// ```
///
/// On 409 Conflict, retries GET → PATCH up to 5 times.
public actor ServiceStatusReconciler {

    // MARK: - Dependencies

    private let serviceClient: any K8sServiceClient
    private let rawRestClient: any RawRestClient
    private let logger: Logger

    /// Callback invoked after the VIP set changes (allocation or release).
    /// Passed by C1 (wiring) to wire up ip addr add on the control-plane gateway (B1a).
    /// Default nil = no callback (backward compatibility).
    private let onVIPsChanged: (@Sendable ([String]) async -> Void)?

    // MARK: - State

    /// VIP allocator
    private var vipAllocator: VIPAllocator

    /// Mapping of Service UID → allocated VIP.
    /// Used for release tracking on deletion and idempotency checks.
    private var uidToVIP: [String: String] = [:]

    // MARK: - AsyncStream handles

    private let serviceStream: AsyncStream<ServiceWatchEvent>
    private let serviceInformer: ServiceInformer

    // MARK: - Constants

    private static let maxRetries = 5

    // MARK: - init

    /// - Parameters:
    ///   - serviceClient:   K8s Service API client (list + watch)
    ///   - rawRestClient:   Raw REST client for status PATCH
    ///   - subnet:          podSubnet string (format: "192.168.<N>.0")
    ///   - vipStart:        Start value of the VIP pool last octet (default: 200)
    ///   - vipEnd:          End value of the VIP pool last octet (default: 250)
    ///   - onVIPsChanged:   Callback invoked with the current full VIP list when the VIP set changes.
    ///                      nil (default) = no-op (backward compatible).
    ///                      C1 (wiring) passes applyVirtualIPs on the control-plane gateway.
    ///   - logger:          Logger
    public init(
        serviceClient: any K8sServiceClient,
        rawRestClient: any RawRestClient,
        subnet: String,
        vipStart: Int = 200,
        vipEnd: Int = 250,
        onVIPsChanged: (@Sendable ([String]) async -> Void)? = nil,
        logger: Logger
    ) {
        self.rawRestClient = rawRestClient
        self.logger = logger
        self.onVIPsChanged = onVIPsChanged
        self.vipAllocator = VIPAllocator(subnet: subnet, start: vipStart, end: vipEnd)

        // Set up the stream for ServiceInformer.
        var continuation: AsyncStream<ServiceWatchEvent>.Continuation!
        let stream = AsyncStream<ServiceWatchEvent> { continuation = $0 }
        self.serviceStream = stream

        self.serviceClient = serviceClient
        self.serviceInformer = ServiceInformer(
            serviceClient: serviceClient,
            logger: logger,
            eventContinuation: continuation
        )
    }

    // MARK: - Public API

    /// Starts the control loop. Runs until the Task is cancelled.
    ///
    /// Called by the C1 (wiring) owner as:
    /// ```swift
    /// Task { await serviceStatusReconciler.run() }
    /// ```
    public func run() async {
        logger.info("ServiceStatusReconciler: starting")

        await withTaskGroup(of: Void.self) { group in
            // Child task 1: ServiceInformer list+watch loop
            group.addTask { [self] in
                await serviceInformer.run()
            }
            // Child task 2: event-driven reconcile loop
            group.addTask { [self] in
                await eventLoop()
            }
        }

        logger.info("ServiceStatusReconciler: stopped")
    }

    // MARK: - Private: event loop

    private func eventLoop() async {
        for await event in serviceStream {
            if Task.isCancelled { break }
            await handleEvent(event)
        }
    }

    private func handleEvent(_ event: ServiceWatchEvent) async {
        switch event {
        case .added(let svc):
            await reconcileAdded(svc)
        case .modified(let svc):
            await reconcileModified(svc)
        case .deleted(let svc):
            await reconcileDeleted(svc)
        }
    }

    // MARK: - Private: individual reconcile handlers

    /// Service added: allocate and write back a VIP if type=LoadBalancer and status is not yet set.
    private func reconcileAdded(_ svc: core.v1.Service) async {
        guard isLoadBalancer(svc) else { return }
        guard let uid = svc.metadata?.uid else { return }

        // Skip if we already allocated a VIP (idempotency against duplicate added events after relist).
        if uidToVIP[uid] != nil { return }

        // Also skip if status is already set (another controller wrote it first).
        if let existing = existingVIP(svc) {
            // Record as allocated so it can be tracked for release.
            uidToVIP[uid] = existing
            logger.debug("ServiceStatusReconciler: detected pre-existing VIP, registering for tracking",
                         metadata: [
                             "namespace": .string(svc.metadata?.namespace ?? ""),
                             "name": .string(svc.metadata?.name ?? ""),
                             "vip": .string(existing),
                         ])
            return
        }

        await allocateAndPatch(svc)
    }

    /// Service modified: re-handle when type changed to LoadBalancer or status was cleared.
    private func reconcileModified(_ svc: core.v1.Service) async {
        guard let uid = svc.metadata?.uid else { return }

        if !isLoadBalancer(svc) {
            // Release the allocated VIP when the type is no longer LoadBalancer.
            if let vip = uidToVIP.removeValue(forKey: uid) {
                vipAllocator.release(vip)
                logger.info("ServiceStatusReconciler: VIP released due to type change",
                            metadata: [
                                "uid": .string(uid),
                                "vip": .string(vip),
                            ])
                // After VIP release: notify gateway of the change.
                await notifyVIPsChanged()
            }
            return
        }

        // When already allocated, verify that status still holds the VIP.
        if let vip = uidToVIP[uid] {
            // Idempotency skip if VIP is still present in status.
            if let current = existingVIP(svc), current == vip { return }
            // Re-write if status was cleared.
            logger.info("ServiceStatusReconciler: status cleared, re-PATCHing",
                        metadata: [
                            "namespace": .string(svc.metadata?.namespace ?? ""),
                            "name": .string(svc.metadata?.name ?? ""),
                            "vip": .string(vip),
                        ])
            await patchStatus(svc: svc, vip: vip)
            // The VIP set is unchanged, but notify idempotently to guarantee gateway convergence (M3).
            await notifyVIPsChanged()
            return
        }

        // Not yet allocated (type just changed to LoadBalancer) → allocate and write back.
        if existingVIP(svc) == nil {
            await allocateAndPatch(svc)
        } else if let existing = existingVIP(svc) {
            uidToVIP[uid] = existing
        }
    }

    /// Service deleted: release the allocated VIP.
    private func reconcileDeleted(_ svc: core.v1.Service) async {
        guard let uid = svc.metadata?.uid else { return }
        if let vip = uidToVIP.removeValue(forKey: uid) {
            vipAllocator.release(vip)
            logger.info("ServiceStatusReconciler: VIP released",
                        metadata: [
                            "namespace": .string(svc.metadata?.namespace ?? ""),
                            "name": .string(svc.metadata?.name ?? ""),
                            "uid": .string(uid),
                            "vip": .string(vip),
                        ])
            // After VIP release: notify gateway of the VIP set change.
            // Replaced unstructured Task with a direct await inside structured concurrency.
            await notifyVIPsChanged()
        }
    }

    // MARK: - Private: VIP allocation + status PATCH

    private func allocateAndPatch(_ svc: core.v1.Service) async {
        guard let uid = svc.metadata?.uid else { return }
        let ns = svc.metadata?.namespace ?? "default"
        let name = svc.metadata?.name ?? ""

        guard let vip = vipAllocator.allocate() else {
            logger.error("ServiceStatusReconciler: VIP pool exhausted",
                         metadata: ["namespace": .string(ns), "name": .string(name)])
            return
        }

        logger.info("ServiceStatusReconciler: VIP allocated",
                    metadata: [
                        "namespace": .string(ns),
                        "name": .string(name),
                        "vip": .string(vip),
                    ])

        uidToVIP[uid] = vip

        await patchStatus(svc: svc, vip: vip)

        // After VIP allocation: notify gateway of the VIP set change.
        await notifyVIPsChanged()
    }

    /// PATCHes status.loadBalancer.ingress.
    /// NodeController pattern: GET to obtain resourceVersion, then PATCH. Retries up to 5 times on 409.
    private func patchStatus(svc: core.v1.Service, vip: String) async {
        let ns = svc.metadata?.namespace ?? "default"
        let name = svc.metadata?.name ?? ""
        let uid = svc.metadata?.uid ?? ""

        let getPath    = "/api/v1/namespaces/\(ns)/services/\(name)"
        let patchPath  = "/api/v1/namespaces/\(ns)/services/\(name)/status"

        for attempt in 1...Self.maxRetries {
            do {
                // GET to obtain the latest resourceVersion.
                let getResp = try await rawRestClient.get(path: getPath)
                guard (200..<300).contains(getResp.statusCode),
                      let body = getResp.body,
                      let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let meta = json["metadata"] as? [String: Any],
                      let rv = meta["resourceVersion"] as? String
                else {
                    logger.warning("ServiceStatusReconciler: failed to obtain resourceVersion from GET",
                                   metadata: [
                                       "namespace": .string(ns),
                                       "name": .string(name),
                                       "attempt": .stringConvertible(attempt),
                                   ])
                    // Do not retry (the Service may have been deleted).
                    // Release the allocated VIP and notify the gateway of the VIP set change.
                    vipAllocator.release(vip)
                    uidToVIP.removeValue(forKey: uid)
                    await notifyVIPsChanged()
                    return
                }

                // Build the PATCH body.
                // content-type: application/strategic-merge-patch+json
                let patchBody: [String: Any] = [
                    "metadata": ["resourceVersion": rv],
                    "status": [
                        "loadBalancer": [
                            "ingress": [["ip": vip]]
                        ]
                    ]
                ]
                let patchData = try JSONSerialization.data(withJSONObject: patchBody)

                let patchResp = try await rawRestClient.patch(
                    path: patchPath,
                    body: patchData,
                    headers: [("Content-Type", "application/strategic-merge-patch+json")]
                )

                if patchResp.statusCode == 409 {
                    // Conflict: re-GET on the next attempt.
                    logger.debug("ServiceStatusReconciler: PATCH 409 Conflict, retrying",
                                 metadata: [
                                     "namespace": .string(ns),
                                     "name": .string(name),
                                     "attempt": .stringConvertible(attempt),
                                 ])
                    if attempt < Self.maxRetries { continue }
                    logger.error("ServiceStatusReconciler: PATCH retry limit exceeded",
                                 metadata: ["namespace": .string(ns), "name": .string(name)])
                    // VIP was allocated but could not be persisted; release it and notify the gateway.
                    vipAllocator.release(vip)
                    uidToVIP.removeValue(forKey: uid)
                    await notifyVIPsChanged()
                    return
                }

                guard (200..<300).contains(patchResp.statusCode) else {
                    let bodyStr = patchResp.body.flatMap { String(data: $0, encoding: .utf8) } ?? "(empty)"
                    logger.error("ServiceStatusReconciler: PATCH failed",
                                 metadata: [
                                     "namespace": .string(ns),
                                     "name": .string(name),
                                     "statusCode": .stringConvertible(patchResp.statusCode),
                                     "body": .string(bodyStr),
                                 ])
                    return
                }

                logger.info("ServiceStatusReconciler: status.loadBalancer.ingress write-back succeeded",
                            metadata: [
                                "namespace": .string(ns),
                                "name": .string(name),
                                "vip": .string(vip),
                                "attempt": .stringConvertible(attempt),
                            ])
                return

            } catch {
                logger.error("ServiceStatusReconciler: error during PATCH",
                             metadata: [
                                 "namespace": .string(ns),
                                 "name": .string(name),
                                 "attempt": .stringConvertible(attempt),
                                 "error": .string("\(error)"),
                             ])
                return
            }
        }
    }

    // MARK: - Private: helpers

    /// Returns true if the Service type is LoadBalancer.
    private func isLoadBalancer(_ svc: core.v1.Service) -> Bool {
        svc.spec?.type == "LoadBalancer"
    }

    /// Returns the first IP in status.loadBalancer.ingress, or nil if not set.
    private func existingVIP(_ svc: core.v1.Service) -> String? {
        svc.status?.loadBalancer?.ingress?.first?.ip
    }

    // MARK: - Private: VIP change notification

    /// Passes the current full VIP list to the onVIPsChanged callback.
    /// Call this after VIP allocation or release (copy is safe as this runs inside actor isolation).
    private func notifyVIPsChanged() async {
        guard let callback = onVIPsChanged else { return }
        let currentVIPs = Array(uidToVIP.values)
        await callback(currentVIPs)
    }
}
