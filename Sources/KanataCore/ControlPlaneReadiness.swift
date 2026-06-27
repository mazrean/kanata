// ControlPlaneReadiness — Component that waits until the control plane is fully started.
//
// Responsibilities:
//   Phase A: Polls /readyz on the apiserver until it returns ok.
//            Connection refused / TLS not yet ready are treated as "keep waiting", not thrown.
//   Phase B: Polls until all 5 control-plane mirror pods in the kube-system namespace
//            are Running and Ready==True.
//   Notifies the caller of progress at each step via an onProgress callback.
//   On timeout, returns a ReadinessResult containing the list of unready components.
//
// Design notes:
//   - Nothing is written to stdout; progress is reported exclusively via the onProgress closure.
//   - Delegates HTTP and JSON decoding to ControlPlaneHealthClient (Task 1 / api).
//   - Sendable / actor-safe: no actor isolation, no state, pure async functions only.
//
// Mirror pod naming convention:
//   kubelet-compatible `<component>-<nodeName>` (matches StaticPodSource.mirrorPodName)
//
// References: docs/adr/0021-multi-cluster.md, Sources/StaticPodSource/StaticPodSource.swift

import Foundation
import Logging

// MARK: - ControlPlaneComponent

/// The 5 components that make up the control plane.
public enum ControlPlaneComponent: String, CaseIterable, Sendable, Hashable, CustomStringConvertible {
    case etcd = "etcd"
    case kubeApiserver = "kube-apiserver"
    case kubeControllerManager = "kube-controller-manager"
    case kubeScheduler = "kube-scheduler"
    case coredns = "coredns"

    /// Prefix of the mirror pod name registered in kube-system (nodeName is appended by the caller).
    public var staticPodName: String { rawValue }

    public var description: String { rawValue }
}

// MARK: - ReadinessProgress

/// Progress event passed to the caller via the onProgress callback.
public enum ReadinessProgress: Sendable {
    /// Phase A: apiserver health check in progress. `attempt` is the attempt count (1-based).
    case apiserverWaiting(attempt: Int)
    /// Phase A: apiserver returned /readyz ok.
    case apiserverReady
    /// Phase B: the Ready state of the specified component changed.
    case componentReady(ControlPlaneComponent)
    /// Phase B: the current number of ready components.
    case progress(ready: Int, total: Int)
    /// Phase C: waiting for the default ServiceAccount. `attempt` is the attempt count (1-based).
    case serviceAccountWaiting(attempt: Int)
    /// Phase C: the default/default ServiceAccount has been created (pod creation is now possible).
    case defaultServiceAccountReady
    /// Phase D: the kube-dns Service in kube-system was created (or already existed).
    case kubeDNSServiceReady
}

// MARK: - ComponentStatus

/// Final state of each component in Phase B.
public struct ComponentStatus: Sendable {
    public let component: ControlPlaneComponent
    public let isReady: Bool
    /// Pod name if found, or nil if the pod does not exist.
    public let podName: String?
}

// MARK: - ReadinessResult

/// Return value of `wait()`.
public struct ReadinessResult: Sendable {
    /// True if all control-plane components were Ready.
    public let success: Bool
    /// Final state of each component.
    public let components: [ComponentStatus]
    /// Time elapsed before timeout or completion.
    public let elapsed: Duration

    /// List of unready components (for error message generation).
    public var notReady: [ControlPlaneComponent] {
        components.filter { !$0.isReady }.map { $0.component }
    }
}

// MARK: - ControlPlaneReadiness

/// Waits until the control plane has finished starting.
///
/// Thread-safe: stateless struct with async functions only. Sendable.
public struct ControlPlaneReadiness: Sendable {

    // MARK: Configuration

    /// Client used for the apiserver health probe and pod list requests.
    private let health: ControlPlaneHealthClient

    /// Raw REST client used directly for Phase D (kube-dns Service creation).
    private let rawClient: any RawRestClient

    /// Node name used when searching for mirror pods (mirror pod name = `<component>-<nodeName>`).
    private let nodeName: String

    /// Combined timeout for Phase A + Phase B. Default is 300 seconds.
    public let timeout: Duration

    /// Polling interval. Default is 3 seconds.
    public let pollInterval: Duration

    /// ClusterIP of the cluster DNS Service (default: "10.96.0.10").
    /// Phase D creates a kube-dns Service with this ClusterIP if it does not already exist.
    private let clusterDNS: String

    private let logger: Logger

    // MARK: - Initialization

    /// - Parameters:
    ///   - client: Client capable of GETing `/readyz` and `/api/v1/namespaces/kube-system/pods`.
    ///   - nodeName: Node name of the VM running the control plane. Used to resolve mirror pod names.
    ///   - clusterDNS: ClusterIP of the cluster DNS Service (default: `"10.96.0.10"`).
    ///     Phase D creates a `kube-dns` Service in `kube-system` with this ClusterIP so that
    ///     `ProxyReconciler` can emit the DNS DNAT rule on the next reconcile.
    ///   - timeout: Combined timeout for all phases (default: 300 seconds).
    ///   - pollInterval: Polling interval (default: 3 seconds).
    ///   - logger: Logger.
    public init(
        client: any RawRestClient,
        nodeName: String,
        clusterDNS: String = "10.96.0.10",
        timeout: Duration = .seconds(300),
        pollInterval: Duration = .seconds(3),
        logger: Logger = Logger(label: "kanata.cp-readiness")
    ) {
        self.rawClient = client
        self.health = ControlPlaneHealthClient(
            client: client,
            logger: logger
        )
        self.nodeName = nodeName
        self.clusterDNS = clusterDNS
        self.timeout = timeout
        self.pollInterval = pollInterval
        self.logger = logger
    }

    // MARK: - Public API

    /// Blocks until the control plane has fully started.
    ///
    /// - Parameter onProgress: Closure that receives progress events. Calls are serialized.
    /// - Returns: A `ReadinessResult` indicating success or timeout. Never throws.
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

        // Phase B: check mirror pod readiness
        let phaseB = await waitForComponents(started: started, onProgress: onProgress)
        guard phaseB.success else { return phaseB }

        // Phase C: wait for the default ServiceAccount.
        // Waits until the serviceaccount controller in kube-controller-manager creates the
        // default/default SA. Without it, the immediately following `kubectl run` fails with
        // "error looking up service account default/default" (Forbidden).
        // There is a lag between all CP components being Ready and the SA being created,
        // so we latch here.
        let phaseCOk = await waitForDefaultServiceAccount(started: started, onProgress: onProgress)
        let elapsed = ContinuousClock.now - started
        guard phaseCOk else {
            logger.warning(
                "ControlPlaneReadiness: timed out waiting for default ServiceAccount",
                metadata: ["elapsed": .string("\(elapsed)")]
            )
            // CP is Ready but SA not yet created → pod creation is impossible, return success=false.
            return ReadinessResult(success: false, components: phaseB.components, elapsed: elapsed)
        }

        await onProgress(.defaultServiceAccountReady)
        logger.info(
            "ControlPlaneReadiness: default ServiceAccount ready",
            metadata: ["elapsed": .string("\(elapsed)")]
        )

        // Phase D: create the kube-dns Service in kube-system (idempotent: 409 is ignored).
        // This unblocks ProxyReconciler's clusterDNS special-case DNAT branch, which only
        // fires when a Service with clusterIP == clusterDNS is present in the watch cache.
        // Without this Service object, no DNAT rule for 10.96.0.10:53 is ever written to nftables
        // and in-cluster DNS resolution via the default resolver path silently times out.
        await createKubeDNSServiceIfAbsent()
        let elapsedD = ContinuousClock.now - started
        await onProgress(.kubeDNSServiceReady)
        logger.info(
            "ControlPlaneReadiness: kube-dns Service ensured",
            metadata: ["elapsed": .string("\(elapsedD)")]
        )
        return ReadinessResult(success: true, components: phaseB.components, elapsed: elapsedD)
    }

    // MARK: - Phase A

    /// Polls `/readyz` until it returns ok. Returns true on success, false on timeout.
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

    /// Polls until all mirror pods in kube-system are Ready.
    /// Uses an individual GET per component (small response) rather than one large listPods call.
    /// Accumulates successful GETs as latched entries in readySet.
    private func waitForComponents(
        started: ContinuousClock.Instant,
        onProgress: @Sendable (ReadinessProgress) async -> Void
    ) async -> ReadinessResult {
        var readySet: Set<ControlPlaneComponent> = []
        let total = ControlPlaneComponent.allCases.count

        while true {
            guard ContinuousClock.now - started < timeout else { break }
            guard !Task.isCancelled else { break }

            // Individual GET per component. Skip already-latched ones to reduce load.
            for component in ControlPlaneComponent.allCases where !readySet.contains(component) {
                let mirrorName = "\(component.staticPodName)-\(nodeName)"
                do {
                    let pod = try await health.getPod(name: mirrorName, namespace: "kube-system")
                    if let pod = pod, pod.isReady {
                        readySet.insert(component)
                        await onProgress(.componentReady(component))
                        logger.info(
                            "ControlPlaneReadiness: component Ready",
                            metadata: [
                                "component": .string(component.rawValue),
                                "pod": .string(mirrorName),
                            ]
                        )
                    }
                } catch {
                    // Transient error: log a warning and continue polling without marking ready.
                    logger.warning(
                        "ControlPlaneReadiness: getPod error (keep waiting)",
                        metadata: [
                            "component": .string(component.rawValue),
                            "error": .string("\(error)"),
                        ]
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

        // Timed out: build the final status using readySet as ground truth (no extra large LIST request).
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

    /// Polls until the `default` ServiceAccount in the `default` namespace is created.
    /// Returns true on success, false on shared-timeout expiry or cancellation.
    /// Both 404 (not yet created) and transient errors are treated as "keep waiting".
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
                // Transient error: log and continue polling.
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

    // MARK: - Phase D

    /// Creates the `kube-dns` Service in `kube-system` if it does not already exist.
    ///
    /// The Service has `clusterIP = clusterDNS` (default: `"10.96.0.10"`) with ports
    /// 53/UDP (`dns`), 53/TCP (`dns-tcp`), and 9153/TCP (`metrics`). No selector is set
    /// because `ProxyReconciler` special-cases the clusterDNS ClusterIP and hardcodes
    /// the DNAT destination to `coreDNSIP:53` (the CoreDNS static pod), bypassing
    /// the normal EndpointSlice-based DNAT path.
    ///
    /// Idempotency: a 409 Conflict response (Service already exists) is treated as success.
    /// Any other non-201 response is logged as a warning but does not block startup — the
    /// Service proxy will just have no DNS DNAT rule until a subsequent reconcile succeeds.
    private func createKubeDNSServiceIfAbsent() async {
        let body: [String: Any] = [
            "apiVersion": "v1",
            "kind": "Service",
            "metadata": [
                "name": "kube-dns",
                "namespace": "kube-system",
            ],
            "spec": [
                "clusterIP": clusterDNS,
                "ports": [
                    ["name": "dns", "port": 53, "protocol": "UDP"],
                    ["name": "dns-tcp", "port": 53, "protocol": "TCP"],
                    ["name": "metrics", "port": 9153, "protocol": "TCP"],
                ],
                "type": "ClusterIP",
            ],
        ]

        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            logger.error("ControlPlaneReadiness: failed to serialize kube-dns Service body")
            return
        }

        do {
            let response = try await rawClient.post(
                path: "/api/v1/namespaces/kube-system/services",
                body: bodyData,
                headers: [("Content-Type", "application/json")]
            )
            switch response.statusCode {
            case 201:
                logger.info(
                    "ControlPlaneReadiness: kube-dns Service created",
                    metadata: ["clusterIP": .string(clusterDNS)])
            case 409:
                // Already exists — idempotent; nothing to do.
                logger.debug(
                    "ControlPlaneReadiness: kube-dns Service already exists (409 — skipping)",
                    metadata: ["clusterIP": .string(clusterDNS)])
            default:
                let bodyStr = response.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                logger.warning(
                    "ControlPlaneReadiness: unexpected response creating kube-dns Service",
                    metadata: [
                        "statusCode": .stringConvertible(response.statusCode),
                        "body": .string(String(bodyStr.prefix(300))),
                    ]
                )
            }
        } catch {
            logger.warning(
                "ControlPlaneReadiness: error creating kube-dns Service (non-fatal)",
                metadata: ["error": .string("\(error)")]
            )
        }
    }
}
