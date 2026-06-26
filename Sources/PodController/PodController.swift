import Foundation
import KanataCore
import Logging
import PodRuntime
import StaticPodSource
import SwiftkubeClient
import SwiftkubeModel

// NOTE: PodLogIndex is defined in KanataCore. PodController conforms to it.

// MARK: - K8sEventClient

/// Protocol abstracting Event creation via SwiftkubeClient.
public protocol K8sEventClient: Sendable {
    func createEvent(namespace: String, _ event: core.v1.Event) async throws -> core.v1.Event
}

extension KubernetesClient: K8sEventClient {
    public func createEvent(namespace: String, _ event: core.v1.Event) async throws -> core.v1.Event {
        try await namespaceScoped(for: core.v1.Event.self).create(inNamespace: .namespace(namespace), event)
    }
}

// MARK: - ConfigMapVolumeRef

/// Tracks a ConfigMap-backed volume mount for periodic sync.
struct ConfigMapVolumeRef: Sendable {
    let namespace: String
    let configMapName: String
    let volumeDir: String
    let items: [core.v1.KeyToPath]?
    let optional: Bool
}

// MARK: - PodController

/// Controller that manages Pod watch → reconcile → status/Event PUT.
///
/// Responsibilities:
/// - Enqueue events from `PodInformer` into the work queue
/// - Detect unsupported fields and record Pod Failed + Event
/// - Hand supported Pods to `PodRuntime` for start/stop
/// - Update Pod status via raw JSON PUT (with conflict retry)
/// - Emit Kubernetes Events (Pulling/Pulled/Created/Started/Killing)
public actor PodController {
    private let config: KanataConfig
    private let podClient: any K8sPodClient
    private let eventClient: any K8sEventClient
    private let rawRestClient: any RawRestClient
    private let podRuntime: any PodRuntime
    private let resolver: Resolver
    private let logger: Logger
    /// Gateway context for this node. Passed to PodRuntime at startPod time (N-7).
    private let nodeNetworkContext: NodeNetworkContext

    /// ExecRunner used for probe execution (implemented by PodRuntime).
    private let execRunner: (any ExecRunner)?
    /// Restart driver invoked on liveness/startup failure (injected after #33 is complete).
    private let restarter: (any ContainerRestarter)?
    /// Source that receives events from the static pod manifest directory. nil disables static pod support.
    private let staticPodSource: (any StaticPodEventSource)?
    /// Client for POST/DELETE of mirror pods to the apiserver. nil disables mirror pod creation.
    private let mirrorPodClient: (any MirrorPodClient)?

    /// Running TokenManagers and their associated Tasks. uid → (manager, task)
    private var tokenManagerTasks: [String: Task<Void, Never>] = [:]

    /// UIDs with a background startPod or stopPod in progress.
    /// Prevents the reconcile loop from launching duplicate operations.
    private var pendingOps: Set<String> = []

    /// Readiness state per container. uid → containerName → isReady
    /// nil when no probe is configured (no condition = considered Ready).
    private var containerReadiness: [String: [String: Bool]] = [:]

    /// Probe management. Holds a ProbeRunner per uid.
    private var probeController = PodProbeController()

    /// Last restartCount at which probes were started, per pod UID.
    /// Used to detect container restarts and re-initialize probes (H4-fix).
    private var probeRestartGeneration: [String: Int32] = [:]

    /// Last restartCount at which postStart hooks were run, per pod UID.
    /// Used to detect container restarts and re-run postStart hooks.
    private var postStartGeneration: [String: Int32] = [:]

    /// ConfigMap volume references per pod UID. Used for periodic volume sync.
    private var configMapVolumes: [String: [ConfigMapVolumeRef]] = [:]

    /// Reference to the informer. Set after start() is called.
    /// Used by PodLogIndex.podUID to resolve (ns, name) → uid from the informer cache.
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

    /// Starts the controller. Stops on task cancellation.
    public func start() async throws {
        logger.info("PodController starting", metadata: ["node": .string(config.nodeName)])

        // Reconnect surviving shims after kanata restarts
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

        // When a shim exits naturally (all containers complete under restartPolicy: Never),
        // re-trigger reconcilePod to transition to Succeeded/Failed.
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
            // ConfigMap volume sync loop — child of the task group so it is automatically
            // cancelled when any sibling task exits (informer throw, cancellation, etc.).
            group.addTask { [self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 30_000_000_000) // 30 seconds
                    await self.syncConfigMapVolumes()
                }
            }
            // Static pod event loop.
            // Must run completely independently of the informer/apiserver connection state
            // (bootstrap chicken-and-egg: reconcile is needed while apiserver starts as a static pod).
            // runStaticPodLoop is non-throwing and absorbs errors, so this task never exits
            // until cancellation — it does not kill the informer/reconcile tasks.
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

    /// Called from the shim exit callback. Fetches the Pod by uid and re-runs reconcilePod.
    private func triggerReconcileForUID(_ uid: String) async {
        logger.debug("PodController: shim exited, triggering reconcile",
                     metadata: ["uid": .string(uid)])
        // Search for the Pod by uid (namespace is unknown, so fall back to default).
        // Ideally we would look up from the PodInformer cached list, but for simplicity
        // we use getAllPods to search among Pods on the node by uid.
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

    /// Consumes the static pod event stream.
    /// Does not depend on apiserver connectivity; errors are swallowed and the loop runs until cancellation.
    /// Reconcile uses the same `reconcilePod` / `reconcileDeletedPod` path as the informer loop.
    /// Each event is processed in an independent Task for parallel execution.
    /// Double-starts are prevented by PodRuntimeImpl.startingPods set + reconcilePod idempotency (getPodStatus check).
    private func runStaticPodLoop(source: any StaticPodEventSource) async {
        logger.info("PodController: static pod loop started")
        for await event in source.events {
            guard !Task.isCancelled else { break }
            // Process each event in an async Task to start etcd/apiserver in parallel.
            // Log and swallow errors; the loop itself continues until cancellation.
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

    /// Routes a static pod event through the reconcile path.
    private func reconcileStaticPodEvent(_ event: StaticPodEvent) async throws {
        switch event {
        case .upserted(let pod):
            try await reconcilePod(pod)
            // Create the mirror pod in a retry loop and push the current runtime status after creation.
            // Swallow apiserver absence and errors; do not block static pod execution.
            if let client = mirrorPodClient {
                Task { [weak self] in
                    guard let self else { return }
                    await self.ensureMirrorPodWithStatus(pod: pod, client: client)
                }
            }
        case .removed(let uid):
            // uid only. The Pod object has been removed from the manifest file,
            // so stop the VM via stopPod. IP release is managed by PodRuntime using the uid.
            do {
                try await podRuntime.stopPod(uid: uid, gracePeriod: .seconds(30))
            } catch PodRuntimeError.podNotFound {
                // Already stopped — ignore
            }
            logger.info("PodController: static pod removed", metadata: ["uid": .string(uid)])
        }
    }

    /// Retries mirror pod creation until it succeeds, then pushes the current runtime status.
    ///
    /// - ensureMirrorPod keeps failing while the apiserver is starting (connectTimeout, etc.).
    /// - A retry loop (up to 36 attempts, exponential backoff base 2s–max 10s) covers several minutes.
    /// - The exit condition is "getPod by mirror name succeeds = mirror pod exists in the apiserver."
    ///   updatePodStatus silently returns on a 404 getPod, so its success cannot be used as the exit signal
    ///   (it would break without creating the mirror pod). After confirming existence, push the current
    ///   runtime status and hand off to the watch/reconcile mechanism.
    /// - Does not block static pod execution (all errors are swallowed).
    private func ensureMirrorPodWithStatus(
        pod: core.v1.Pod,
        client: any MirrorPodClient,
        retryIntervals: [Duration]? = nil
    ) async {
        guard let uid = pod.metadata?.uid,
              let name = pod.metadata?.name else { return }
        let namespace = pod.metadata?.namespace ?? "kube-system"
        // static pod → mirror name (the apiserver-side name used for getPod / status PUT).
        guard let mirrorName = apiserverPodName(for: pod) else { return }

        // Test-injectable interval list. When nil, uses exponential backoff (base 2s–max 10s).
        let intervals: [Duration]? = retryIntervals
        let maxAttempts = intervals.map { $0.count } ?? 36

        var attempt = 0
        while attempt < maxAttempts {
            guard !Task.isCancelled else { break }

            // Create mirror pod (idempotent; swallow create failures).
            await ensureMirrorPod(pod: pod, client: client)

            // Explicitly confirm that the mirror pod exists in the apiserver.
            // updatePodStatus silently returns on 404, so it cannot be used as proof of early exit
            // (it would break without creating the mirror pod).
            // Use "getPod by mirror name succeeds = create reached the apiserver" as the exit condition.
            let mirrorExists = (try? await podClient.getPod(namespace: namespace, name: mirrorName)) != nil
            if mirrorExists {
                // Push the current runtime status before breaking.
                if let status = try? await podRuntime.getPodStatus(uid: uid),
                   status.phase == "Running" || status.phase == "Succeeded" || status.phase == "Failed" {
                    try? await updatePodStatus(pod: pod, runtimeStatus: status)
                }
                logger.info("PodController: mirror pod exists, status pushed, handing off to reconcile",
                            metadata: ["name": .string(name), "uid": .string(uid)])
                return
            }

            // Mirror pod not yet present (getPod 404) → do not break; backoff and retry.
            logger.debug("PodController: mirror pod not yet present, will retry",
                         metadata: ["name": .string(name), "attempt": .stringConvertible(attempt + 1)])

            // backoff sleep
            let sleepDuration: Duration
            if let intervals {
                sleepDuration = intervals[attempt]
            } else {
                // Exponential backoff: 2s * 2^attempt, capped at 10s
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

    /// Best-effort POST of a mirror pod to the apiserver.
    /// Failures do not affect static pod operation (fully decoupled background process).
    private func ensureMirrorPod(pod: core.v1.Pod, client: any MirrorPodClient) async {
        guard let name = pod.metadata?.name else { return }
        let namespace = pod.metadata?.namespace ?? "kube-system"

        var annotations = pod.metadata?.annotations ?? [:]
        let stableUID = annotations[StaticPodSource.MirrorAnnotation.mirror]
            ?? pod.metadata?.uid
            ?? UUID().uuidString

        // Do not duplicate annotations already set by the architect
        if annotations[StaticPodSource.MirrorAnnotation.mirror] == nil {
            annotations[StaticPodSource.MirrorAnnotation.mirror] = stableUID
        }
        if annotations[StaticPodSource.MirrorAnnotation.source] == nil {
            annotations[StaticPodSource.MirrorAnnotation.source] = "file"
        }
        // Skip hash unless the source has already set it (byte sequence is unknown)

        let mirrorName = StaticPodSource.mirrorPodName(
            staticPodName: name, nodeName: config.nodeName)

        var mirrorMeta = pod.metadata ?? meta.v1.ObjectMeta()
        mirrorMeta.name = mirrorName
        mirrorMeta.namespace = namespace
        mirrorMeta.uid = nil            // assigned by the apiserver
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

    /// Handles Pod add and update events.
    private func reconcilePod(_ pod: core.v1.Pod) async throws {
        guard let uid = pod.metadata?.uid,
              let namespace = pod.metadata?.namespace,
              let name = pod.metadata?.name else { return }

        // Mirror pods (with the kubernetes.io/config.mirror annotation) are apiserver-visible
        // shadows; the real instance is already running via the static pod source (deterministic UID).
        // Re-calling startPod for a mirror pod returned by an apiserver watch would double-start it
        // on the same fixed IP as the static pod itself, causing both to collide and die.
        // Mirror pods have no VM, so return early here
        // (status push is handled separately by handleReadinessChange addressed to the mirror name).
        // Note: pods emitted as events by the static pod source carry no mirror annotation
        //       (StaticPodSource.scan attaches only source/hash/static-pod to the real pod; mirror is a separate copy).
        if pod.metadata?.annotations?[StaticPodSource.MirrorAnnotation.mirror] != nil {
            logger.debug("PodController: skipping mirror pod (apiserver-visible shadow of static pod)",
                         metadata: ["namespace": .string(namespace), "name": .string(name)])
            return
        }

        // Note: regular Pods (e.g., ingress controllers) are processed even in system namespaces like kube-system.
        // Double-starting the static pod body/mirror is prevented by the mirror pod skip above.
        // Non-VM DaemonSets (e.g., kindnet) are handled by running them on a separate host (overlay-e2e-gotchas).

        // If deletionTimestamp is set, follow the graceful deletion flow
        if pod.metadata?.deletionTimestamp != nil {
            logger.info("PodController: deletionTimestamp detected",
                        metadata: ["namespace": .string(namespace), "name": .string(name)])
            // If the Pod does not exist in PodRuntime it is already stopped.
            // A Succeeded status has already been PUT, so another stop → status PUT is unnecessary.
            // Calling stopPodGracefully without this check would trigger a watch event from the PUT
            // and create a deletionTimestamp loop.
            let existingStatus = try? await podRuntime.getPodStatus(uid: uid)
            guard existingStatus != nil else {
                logger.debug("PodController: pod already stopped, skipping",
                             metadata: ["namespace": .string(namespace), "name": .string(name)])
                return
            }
            guard !pendingOps.contains(uid) else { return }
            pendingOps.insert(uid)
            let gracePeriod = Duration.seconds(Int(pod.spec?.terminationGracePeriodSeconds ?? 30))
            Task { [self] in
                defer { self.pendingOps.remove(uid) }
                do {
                    try await self.stopPodGracefully(pod: pod, gracePeriod: gracePeriod)
                } catch {
                    self.logger.warning("PodController: background stopPodGracefully failed",
                                       metadata: ["namespace": .string(namespace), "name": .string(name),
                                                  "uid": .string(uid), "error": .string("\(error)")])
                }
            }
            return
        }

        // Validate unsupported fields
        if let reason = validatePodSpec(pod) {
            logger.warning("PodController: unsupported field, failing pod",
                           metadata: ["uid": .string(uid), "reason": .string(reason)])
            try await failPod(pod: pod, reason: reason)
            try await emitEvent(pod: pod, reason: "UnsupportedField",
                                message: reason, eventType: "Warning")
            // Defense-in-depth: if a ReplicaSet/RC/Deployment-owned pod is rejected by validation
            // it must be deleted so the RS controller does not accumulate unbounded Failed pods
            // (each rejected pod is never cleaned up by kanata, causing runaway growth — RS-owned
            // rejected pod accumulation bug). Job-owned pods are intentionally excluded: the Job
            // controller tracks completion via a finalizer and must observe the Failed phase itself.
            let owners = pod.metadata?.ownerReferences ?? []
            let isRSOwned = owners.contains { ["ReplicaSet", "ReplicationController", "Deployment"].contains($0.kind) }
            let isJobOwned = owners.contains { $0.kind == "Job" }
            if isRSOwned && !isJobOwned {
                logger.info("PodController: deleting RS/RC/Deployment-owned rejected pod to prevent runaway accumulation",
                            metadata: ["namespace": .string(namespace), "name": .string(name)])
                try? await podClient.deletePod(namespace: namespace, name: name)
            }
            return
        }

        // No-op if already Running / Succeeded / Failed (idempotent)
        // Succeeded/Failed are terminal states after a restartPolicy: Never Pod completes normally or abnormally.
        // Even if the shim stops and getPodStatus returns nil, do not restart
        // if the K8s-side phase is already Succeeded/Failed.
        let podPhase = pod.status?.phase ?? ""
        if podPhase == "Succeeded" || podPhase == "Failed" {
            return
        }
        if let status = try await podRuntime.getPodStatus(uid: uid) {
            switch status.phase {
            case "Pending":
                // startPod or restart is in progress — do nothing
                return
            case "Running":
                // Re-run postStart hooks after container restart.
                // Same restart detection as H4-fix for probes: compare totalRestarts
                // against the generation recorded when postStart last ran.
                let totalRestarts = status.containerStatuses.reduce(Int32(0)) { $0 + $1.restartCount }
                if let lastGen = postStartGeneration[uid], lastGen != totalRestarts {
                    let podHasPostStart = hasAnyPostStart(pod)
                    if podHasPostStart, let runner = execRunner, let usablePodIP = status.podIP {
                        logger.info("PodController: re-running postStart hooks after restart",
                                    metadata: ["namespace": .string(namespace), "name": .string(name),
                                               "uid": .string(uid),
                                               "previous_generation": .stringConvertible(lastGen),
                                               "current_restarts": .stringConvertible(totalRestarts)])
                        let lc = LifecycleRunner(execRunner: runner, logger: logger)
                        // Set generation before the suspension point to prevent a concurrent
                        // reconcile from launching a second runPostStart for the same pod.
                        // On failure paths below we update to totalRestarts too so the
                        // restart-triggered reconcile does not re-fire an already-restarting hook.
                        postStartGeneration[uid] = totalRestarts
                        if let fail = await lc.runPostStart(pod: pod, podUID: uid, podIP: usablePodIP) {
                            try? await emitEvent(
                                pod: pod,
                                reason: "FailedPostStartHook",
                                message: "Exec lifecycle hook for container \(fail.container) failed: \(fail.message)",
                                eventType: "Warning"
                            )
                            try? await updatePodStatus(pod: pod, runtimeStatus: status)
                            let policy = pod.spec?.restartPolicy ?? "Always"
                            if policy == "Never" || restarter == nil {
                                try await failPod(pod: pod, reason: "PostStartHookError")
                            } else {
                                await restarter?.restartContainer(podUID: uid, containerName: fail.container)
                            }
                            return
                        }
                    }
                }

                // Running — PUT status to refresh restartCount etc.
                try await updatePodStatus(pod: pod, runtimeStatus: status)

                // H4-fix: After a container restart triggered by a liveness/startup probe,
                // the old ProbeRunner's runLoop exits (liveness/startup exit after triggering
                // restart). The exitCallback fires reconcilePod, which lands here with phase
                // "Running" but no active probe runners. Without re-starting probes, subsequent
                // liveness failures are never detected and the container appears healthy forever.
                //
                // Detect restarts by comparing the current total restartCount against the
                // generation recorded when probes were last started. When they differ, the
                // container has been restarted since probes were initialized — stop and re-create
                // them. startProbes calls stopProbes first, so this is idempotent.
                let probeLastGen = probeRestartGeneration[uid]
                if probeLastGen == nil || probeLastGen != totalRestarts {
                    let podHasProbes = (pod.spec?.containers ?? []).contains { c in
                        c.livenessProbe != nil || c.readinessProbe != nil || c.startupProbe != nil
                    }
                    if podHasProbes, let runner = execRunner, let usablePodIP = status.podIP {
                        logger.info("PodController: restarting probes after container restart",
                                    metadata: ["namespace": .string(namespace), "name": .string(name),
                                               "uid": .string(uid),
                                               "previous_generation": .stringConvertible(probeLastGen ?? -1),
                                               "current_restarts": .stringConvertible(totalRestarts)])
                        probeRestartGeneration[uid] = totalRestarts
                        await startProbes(pod: pod, podUID: uid, podIP: usablePodIP, execRunner: runner)
                    }
                }
                return
            case "Succeeded":
                // All containers exited normally — PUT phase as Succeeded and finish
                try await updatePodStatus(pod: pod, runtimeStatus: status)
                return
            case "Failed":
                // Container exited abnormally — PUT phase as Failed and finish
                try await updatePodStatus(pod: pod, runtimeStatus: status)
                return
            default:
                break
            }
        }

        // Start the Pod in a background Task so the reconcile loop can continue.
        guard !pendingOps.contains(uid) else { return }
        pendingOps.insert(uid)
        Task { [self] in
            defer { self.pendingOps.remove(uid) }
            do {
                try await self.startPod(pod)
            } catch {
                self.logger.warning("PodController: background startPod failed",
                                   metadata: ["namespace": .string(namespace), "name": .string(name),
                                              "uid": .string(uid), "error": .string("\(error)")])
            }
        }
    }

    /// Handles Pod deletion events.
    private func reconcileDeletedPod(_ pod: core.v1.Pod) async throws {
        guard let uid = pod.metadata?.uid else { return }
        guard !pendingOps.contains(uid) else { return }
        pendingOps.insert(uid)
        let gracePeriod = Duration.seconds(Int(pod.spec?.terminationGracePeriodSeconds ?? 30))
        Task { [self] in
            defer { self.pendingOps.remove(uid) }
            do {
                try await self.podRuntime.stopPod(uid: uid, gracePeriod: gracePeriod)
            } catch PodRuntimeError.podNotFound {
                // Already stopped — ignore
            } catch {
                self.logger.warning("PodController: background reconcileDeletedPod failed",
                                   metadata: ["uid": .string(uid), "error": .string("\(error)")])
            }
            // Clean up all per-pod state that stopPodGracefully would normally remove.
            // This covers force-delete / DELETED watch events that bypass stopPodGracefully.
            await self.cleanupPodState(uid: uid)
        }
    }

    /// Removes all per-pod in-memory state. Called from both stopPodGracefully and
    /// reconcileDeletedPod so that force-deleted pods do not leak entries.
    private func cleanupPodState(uid: String) async {
        await probeController.stopProbes(podUID: uid)
        containerReadiness.removeValue(forKey: uid)
        probeRestartGeneration.removeValue(forKey: uid)
        postStartGeneration.removeValue(forKey: uid)
        configMapVolumes.removeValue(forKey: uid)
        tokenManagerTasks[uid]?.cancel()
        tokenManagerTasks.removeValue(forKey: uid)
    }

    // MARK: - Pod lifecycle

    private func startPod(_ pod: core.v1.Pod) async throws {
        guard let uid = pod.metadata?.uid,
              let namespace = pod.metadata?.namespace,
              let name = pod.metadata?.name else { return }

        // emitEvent is best-effort. Not awaited so apiserver absence does not block.
        Task { try? await self.emitEvent(pod: pod, reason: "Pulling", message: "Pulling images", eventType: "Normal") }

        // Step 1: Reserve an IP first. podIP is needed for downwardAPI status.podIP fieldRef resolution.
        // Static pods (annotation kanata.io/static-pod-ip) reserve a fixed IP without allocating one
        // (ADR-0014 option B: vmnet fixed IP. CP listens on a hardcoded IP within the podSubnet).
        let podIP: String
        if let fixedIP = pod.metadata?.annotations?["kanata.io/static-pod-ip"], !fixedIP.isEmpty {
            // Register the fixed IP in the IP pool to prevent double-allocation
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

        // Step 2: If a projected SA token is required, start the TokenManager and pre-fetch the token.
        // saTokens is a map of audience → JWT token.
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
            // Wait for the first token to be issued.
            // Tokens are passed from TokenManager → PodController via an AsyncStream.
            let (firstTokenStream, firstTokenContinuation) =
                AsyncStream<[String: String]>.makeStream()
            let task = Task {
                await tokenManager.run { tokens in
                    firstTokenContinuation.yield(tokens)
                }
            }
            tokenManagerTasks[uid] = task

            // Wait until the first token arrives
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

        // Step 3: Resolve ConfigMap/Secret/env/downwardAPI/volume via Resolver.
        // On failure, release the reserved IP and keep the Pod in Pending.
        let spec: PodSpec
        do {
            let resolved = try await resolver.resolve(pod: pod, podIP: podIP, saTokens: saTokens)
            spec = resolved.withPodIP(podIP)

            // Track ConfigMap volumes for periodic sync
            var cmRefs: [ConfigMapVolumeRef] = []
            let podVolumesDir = "\(resolver.runDir)/pods/\(uid)/volumes"
            for vol in pod.spec?.volumes ?? [] {
                if let cmVol = vol.configMap {
                    let cmName = cmVol.name ?? ""
                    if !cmName.isEmpty {
                        cmRefs.append(ConfigMapVolumeRef(
                            namespace: namespace,
                            configMapName: cmName,
                            volumeDir: "\(podVolumesDir)/\(vol.name)",
                            items: cmVol.items,
                            optional: cmVol.optional ?? false
                        ))
                    }
                }
            }
            if !cmRefs.isEmpty {
                configMapVolumes[uid] = cmRefs
            }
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

        // N-7: nodeNetworkContext is injected at init. Pass this node's gateway IP/UID.
        // CP static Pods (kanata.io/static-pod: "true") use the vmnet host bridge (.1) as the gateway.
        // This allows the host APIServerProxy to connect to the apiserver VM directly via ARP/TCP.
        let isStaticPod = pod.metadata?.annotations?["kanata.io/static-pod"] == "true"
        let nodeContext = isStaticPod
            ? NodeNetworkContext(gatewayIP: nodeNetworkContext.gatewayIP,
                                 gatewayIPv6: nodeNetworkContext.gatewayIPv6,
                                 gatewayUID: nodeNetworkContext.gatewayUID,
                                 useHostGateway: true,
                                 serviceCIDR: nodeNetworkContext.serviceCIDR,
                                 nodeName: nodeNetworkContext.nodeName)
            : nodeNetworkContext
        let status: PodRuntimeStatus
        do {
            status = try await podRuntime.startPod(pod: spec, nodeContext: nodeContext)
        } catch {
            logger.error("PodController: startPod failed",
                         metadata: ["namespace": .string(namespace), "name": .string(name),
                                    "error": .string("\(error)")])
            // Emit a Warning event so kubectl describe shows image pull failure context.
            // "Failed" reason matches what the upstream kubelet emits for ErrImagePull.
            let images = spec.containers.map(\.image).joined(separator: ", ")
            Task { try? await self.emitEvent(pod: pod, reason: "Failed",
                                             message: "Failed to start pod (images: \(images)): \(error)",
                                             eventType: "Warning") }
            try await failPod(pod: pod, reason: "StartFailed: \(error)", imagePullFailed: isImagePullError(error))
            return
        }

        // M5-fix: PUT status with startTime immediately after VM boot, before post-boot work
        // (ClusterIP route injection, events, postStart hooks). The Job controller uses
        // pod.status.startTime to calculate activeDeadlineSeconds; delaying this PUT by the
        // duration of post-boot setup (~10-30s) causes the deadline check to fire late.
        // A second PUT after postStart hooks (line below) will update container readiness etc.
        try await updatePodStatus(pod: pod, runtimeStatus: status)

        // Inject a specific route for the service ClusterIP range into CP static pods.
        //
        // CP static pods (useHostGateway=true) have their default route pointing at the vmnet
        // host bridge (.1). Consequently, packets destined for ClusterIP addresses (e.g. 10.96.0.0/12)
        // are sent to the host rather than to the gateway VM, which performs ClusterIP→endpoint DNAT.
        // This causes kube-apiserver to fail to reach the metrics-server ClusterIP, keeping the
        // v1beta1.metrics.k8s.io APIService Available=False and blocking namespace deletion.
        //
        // Fix: after the pod is running and its shim is reachable, inject a `route replace <serviceCIDR>
        // via <gatewayIP> dev eth0` into the guest. CP static pods run from upstream **distroless**
        // images, so the container rootfs/netns has neither a shell nor iproute2 (`ip`) — the route
        // is therefore applied via kanata-probe (the static binary virtiofs-injected into every Pod
        // VM at /run/kanata/bin/kanata-probe) using its netlink-based `route` subcommand, which exec
        // runs inside the container netns where eth0 lives. `route replace` is idempotent. Best-effort:
        // on failure, log a warning only (the route self-heals on the next reconcile).
        if needsClusterIPRoute(
            useHostGateway: nodeContext.useHostGateway,
            isGatewayPod: false,  // gateway pods never have isStaticPod=true
            serviceCIDR: nodeContext.serviceCIDR
        ) {
            // Use the first app container as the exec target. CP static pods each have exactly one
            // container (kube-apiserver / etcd / coredns); kanata-probe is available in every guest
            // regardless of the (distroless) container image, since it is injected via virtiofs.
            if let firstContainer = spec.containers.first {
                let routeArgs = clusterIPRouteArgs(
                    serviceCIDR: nodeContext.serviceCIDR,
                    gatewayIP: nodeContext.gatewayIP
                )
                do {
                    if let result = try await podRuntime.execInPod(
                        uid: uid,
                        containerID: firstContainer.name,
                        args: routeArgs
                    ) {
                        if result.exitCode == 0 {
                            logger.info("PodController: ClusterIP route injected",
                                        metadata: ["namespace": .string(namespace), "name": .string(name),
                                                   "serviceCIDR": .string(nodeContext.serviceCIDR),
                                                   "via": .string(nodeContext.gatewayIP)])
                        } else {
                            logger.warning("PodController: ClusterIP route injection failed (non-zero exit)",
                                           metadata: ["namespace": .string(namespace), "name": .string(name),
                                                      "exit": .stringConvertible(result.exitCode),
                                                      "stderr": .string(result.stderr.prefix(200).description)])
                        }
                    } else {
                        logger.warning("PodController: ClusterIP route injection skipped (shim not found)",
                                       metadata: ["namespace": .string(namespace), "name": .string(name)])
                    }
                } catch {
                    logger.warning("PodController: ClusterIP route injection error (best-effort, continuing)",
                                   metadata: ["namespace": .string(namespace), "name": .string(name),
                                              "error": .string("\(error)")])
                }
            }
        }

        // Pulled/Created/Started events emitted only after startPod succeeds.
        // Emitting before success would falsely imply pull/create completion on error paths.
        // Emit sequentially (not three concurrent Tasks): concurrent emits race on the
        // millisecond-precision event name and 409-collide, dropping all but one reason. The event
        // name now also carries a reason suffix for uniqueness; sequential ordering keeps the
        // first/lastTimestamps in a sensible Pulled→Created→Started progression.
        Task { [pod] in
            try? await self.emitEvent(pod: pod, reason: "Pulled", message: "Images pulled", eventType: "Normal")
            try? await self.emitEvent(pod: pod, reason: "Created", message: "Pod VM created", eventType: "Normal")
            try? await self.emitEvent(pod: pod, reason: "Started", message: "Pod VM started", eventType: "Normal")
        }

        // postStart hooks: run sequentially, awaited, BEFORE reporting Running (D-block-Running).
        // kubelet has no timeout; we apply a 120s defensive ceiling (D-timeout) to avoid wedging.
        //
        // Note — on postStart failure with restartPolicy != Never, kanata restarts the WHOLE pod VM
        // via the restarter (ADR-0006 Case A; no per-container kill exists). The failed container's
        // entrypoint keeps running until the backoff-delayed VM restart — a deliberate architectural
        // deviation from kubelet's behavior of immediately killing the container on postStart failure.
        let initialRestarts = status.containerStatuses.reduce(Int32(0)) { $0 + $1.restartCount }
        postStartGeneration[uid] = initialRestarts
        if let runner = execRunner, let usablePodIP = status.podIP {
            let lc = LifecycleRunner(execRunner: runner, logger: logger)
            if let fail = await lc.runPostStart(pod: pod, podUID: uid, podIP: usablePodIP) {
                try? await emitEvent(
                    pod: pod,
                    reason: "FailedPostStartHook",
                    message: "Exec lifecycle hook for container \(fail.container) failed: \(fail.message)",
                    eventType: "Warning"
                )
                let policy = pod.spec?.restartPolicy ?? "Always"
                if policy == "Never" || restarter == nil {
                    try await failPod(pod: pod, reason: "PostStartHookError")
                } else {
                    await restarter?.restartContainer(podUID: uid, containerName: fail.container)
                }
                return
            }
        } else if hasAnyPostStart(pod) {
            logger.warning("PodController: postStart hooks skipped (no execRunner / podIP)",
                           metadata: ["namespace": .string(namespace), "name": .string(name),
                                      "uid": .string(uid),
                                      "hasExecRunner": .stringConvertible(execRunner != nil),
                                      "hasPodIP": .stringConvertible(status.podIP != nil)])
        }

        try await updatePodStatus(pod: pod, runtimeStatus: status)

        // Start probes. Probes are not run if no ExecRunner is available.
        if let runner = execRunner, let usablePodIP = status.podIP {
            let totalRestarts = status.containerStatuses.reduce(Int32(0)) { $0 + $1.restartCount }
            probeRestartGeneration[uid] = totalRestarts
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
        // If readiness probes are configured, initialize state as "unchecked = NotReady"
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
            eventCallback: { [weak self] uid, probeType, reason, message in
                guard let self else { return }
                await self.handleProbeEvent(pod: podRef, reason: reason, message: message)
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

        // Update Pod status to reflect the Ready condition
        guard let namespace = pod.metadata?.namespace,
              let apiserverName = apiserverPodName(for: pod) else { return }
        do {
            let currentPod = try await podClient.getPod(namespace: namespace, name: apiserverName)
            if let status = try await podRuntime.getPodStatus(uid: podUID) {
                // PUT with readiness reflected in runtimeStatus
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

    // MARK: - Probe event handling (M4/L3)

    /// Emits a K8s event triggered by a probe failure (Unhealthy) or container kill (Killing).
    /// Best-effort: errors are logged but never block the probe loop.
    private func handleProbeEvent(
        pod: core.v1.Pod,
        reason: String,
        message: String
    ) async {
        let eventType = "Warning"
        do {
            try await emitEvent(pod: pod, reason: reason, message: message, eventType: eventType)
        } catch {
            logger.warning("PodController: probe event emit failed",
                           metadata: ["reason": .string(reason), "error": .string("\(error)")])
        }
    }

    // MARK: - SA Token helpers

    /// Returns whether the Pod has a serviceAccountToken projected volume source.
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

    /// Collects ServiceAccountToken audiences from the Pod's projected volumes.
    ///
    /// When no audience is explicitly specified, the empty string `""` is used as a sentinel
    /// to tell TokenManager to use the apiserver's default audience.
    /// "kubernetes.io" is not substituted because NodeRestriction enforces
    /// "requested audience ⊆ Pod volume declared audience" (M12 fix).
    private func collectSATokenAudiences(_ pod: core.v1.Pod) -> [String] {
        var audiences: [String] = []
        for vol in pod.spec?.volumes ?? [] {
            if let proj = vol.projected {
                for src in proj.sources ?? [] {
                    if let sat = src.serviceAccountToken {
                        // Do not substitute "kubernetes.io" when audience is unspecified.
                        // Use empty string "" as a sentinel to omit the audiences field in TokenRequest.
                        audiences.append(sat.audience ?? "")
                    }
                }
            }
        }
        // Even when volumes are empty or no projected volume exists, return sentinel ""
        // so a default SA token is issued (TokenRequest omits audiences → apiserver applies default).
        return audiences.isEmpty ? [""] : audiences
    }

    /// Returns true iff any container in the pod has a preStop lifecycle hook configured.
    private func hasAnyPreStop(_ pod: core.v1.Pod) -> Bool {
        return pod.spec?.containers.contains { $0.lifecycle?.preStop != nil } ?? false
    }

    /// Returns true iff any container in the pod has a postStart lifecycle hook configured.
    private func hasAnyPostStart(_ pod: core.v1.Pod) -> Bool {
        return pod.spec?.containers.contains { $0.lifecycle?.postStart != nil } ?? false
    }

    /// Reason for stopping a pod. Determines the terminal phase.
    private enum StopReason {
        /// Normal graceful deletion (deletionTimestamp set by user or controller).
        /// Terminal phase is inferred from container exit codes.
        case deletion
        /// Pod exceeded its activeDeadlineSeconds. Terminal phase is always "Failed".
        case deadlineExceeded
    }

    private func stopPodGracefully(pod: core.v1.Pod, gracePeriod: Duration, reason: StopReason = .deletion) async throws {
        guard let uid = pod.metadata?.uid,
              let namespace = pod.metadata?.namespace,
              let name = pod.metadata?.name else { return }

        // Stop probes and clean up all per-pod state
        await cleanupPodState(uid: uid)

        try await emitEvent(pod: pod, reason: "Killing",
                            message: "Stopping pod with grace period \(gracePeriod)",
                            eventType: "Normal")

        // preStop hooks: best-effort, bounded by gracePeriod (+2s allowance inside runPreStop).
        // Failures emit events but NEVER block termination (D-preStop-budget).
        //
        // Note — intentionally unimplemented: core.v1.Lifecycle.stopSignal (k8s 1.34) is not
        // handled; the VM runtime issues its own stop signal independently.
        //
        // Note — force-delete and static-pod removal (grace-period=0, which arrives via the
        // DELETED watch path / reconcileDeletedPod) do NOT run preStop — matching kubelet's
        // behavior that grace=0 skips preStop hooks.
        var stopBudget = gracePeriod
        if hasAnyPreStop(pod) {
            if let runner = execRunner {
                let podIP = (try? await podRuntime.getPodStatus(uid: uid))?.podIP ?? ""
                let lc = LifecycleRunner(execRunner: runner, logger: logger)
                let (failures, elapsed) = await lc.runPreStop(
                    pod: pod, podUID: uid, podIP: podIP, budget: gracePeriod)
                for f in failures {
                    try? await emitEvent(
                        pod: pod,
                        reason: "FailedPreStopHook",
                        message: "Exec lifecycle hook for container \(f.container) failed: \(f.message)",
                        eventType: "Warning"
                    )
                }
                stopBudget = max(.seconds(1), gracePeriod - elapsed)
            } else {
                logger.warning("PodController: preStop hooks skipped (no execRunner)",
                               metadata: ["namespace": .string(namespace), "name": .string(name),
                                          "uid": .string(uid)])
            }
        }

        // M6-fix: determine terminal phase based on stop reason and pre-stop container status.
        // - deadlineExceeded: always "Failed" (kubelet behavior for activeDeadlineSeconds).
        // - deletion: infer from container exit codes — "Succeeded" only if all containers
        //   had already exited cleanly (exit 0) before we killed the pod.
        let terminalPhase: String
        switch reason {
        case .deadlineExceeded:
            terminalPhase = "Failed"
        case .deletion:
            let preStopStatus = try? await podRuntime.getPodStatus(uid: uid)
            if let s = preStopStatus, s.phase == "Succeeded" {
                terminalPhase = "Succeeded"
            } else {
                // Pod was still running or had failures → force-terminated.
                terminalPhase = "Failed"
            }
        }

        do {
            try await podRuntime.stopPod(uid: uid, gracePeriod: stopBudget)
        } catch PodRuntimeError.podNotFound {
            // Already stopped — ignore
        }
        let terminalStatus = PodRuntimeStatus(
            podUID: uid,
            phase: terminalPhase,
            podIP: nil,
            containerStatuses: [],
            startTime: nil
        )
        try await updatePodStatus(pod: pod, runtimeStatus: terminalStatus)
        // Signal kube-apiserver to complete Pod deletion.
        // As a virtual kubelet, we DELETE the Pod ourselves after stopPod completes,
        // which causes kube-apiserver to remove the Pod object.
        // (A PUT of phase: Succeeded/Failed alone does not cause kube-apiserver to auto-delete the Pod)
        //
        // EXCEPTION — Job-owned Pods: do NOT delete the pod object here.
        // Since k8s 1.26, the Job controller tracks completion via the finalizer
        // `batch.kubernetes.io/job-tracking`. It observes the terminal phase (Succeeded/Failed),
        // increments .status.succeeded/.status.failed, then removes the finalizer,
        // after which GC deletes the pod.
        // Deleting before the Job controller reconciles causes the finalizer to never be removed,
        // counters to never increment, and the Job to spawn pods infinitely (F-Job).
        // CronJob→Job→Pod also has kind==Job in ownerReferences, so this guard covers CronJobs too.
        let isJobPod = pod.metadata?.ownerReferences?.contains { $0.kind == "Job" } ?? false
        if isJobPod {
            logger.info("PodController: skipping deletePod for Job-owned pod (Job controller handles GC)",
                        metadata: ["namespace": .string(namespace), "name": .string(name)])
        } else {
            // Bounded retry on transient delete failures (mirrors the status-PUT retry loop).
            // If deletePod fails and is not retried, the Pod object lingers, the namespace
            // controller can't finish, and the namespace is stuck Terminating. deletePod treats a
            // 404 (already gone) as success internally, so we only retry genuine transient errors.
            let maxRetries = 5
            for attempt in 1...maxRetries {
                do {
                    try await podClient.deletePod(namespace: namespace, name: name)
                    logger.info("PodController: pod deleted from apiserver",
                                metadata: ["namespace": .string(namespace), "name": .string(name)])
                    break
                } catch {
                    if attempt < maxRetries {
                        logger.warning("PodController: pod delete from apiserver failed, retrying",
                                       metadata: ["namespace": .string(namespace), "name": .string(name),
                                                  "attempt": .stringConvertible(attempt),
                                                  "error": .string("\(error)")])
                        try? await Task.sleep(nanoseconds: 200_000_000 * UInt64(attempt))
                        continue
                    }
                    logger.warning("PodController: pod delete from apiserver failed after retries",
                                   metadata: ["namespace": .string(namespace), "name": .string(name),
                                              "error": .string("\(error)")])
                }
            }
        }
    }

    // MARK: - Pod status PUT

    /// Updates Pod status via raw JSON PUT. Retries up to 5 times on 409 conflict.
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

    /// Marks a Pod as Failed (or Pending for image pull failures) and PUTs the status.
    /// - imagePullFailed: when true, phase is set to "Pending" (not "Failed") and
    ///   containerStatuses carry state.waiting.reason="ErrImagePull"
    ///   so that `kubectl describe pod` shows the image pull failure reason.
    ///   This matches real kubelet behavior: image pull failures keep the pod in Pending
    ///   with ErrImagePull / ImagePullBackOff waiting reasons, not terminal Failed.
    private func failPod(pod: core.v1.Pod, reason: String, imagePullFailed: Bool = false) async throws {
        let uid = pod.metadata?.uid ?? ""
        let containers = pod.spec?.containers ?? []
        let initContainers = pod.spec?.initContainers ?? []
        let waitingReason = imagePullFailed ? "ErrImagePull" : nil
        // M7: Image pull failures keep the pod in Pending (kubelet behavior).
        // Other failures are terminal → Failed.
        let phase = imagePullFailed ? "Pending" : "Failed"

        func makeFailedStatus(_ c: core.v1.Container) -> ContainerRuntimeStatus {
            ContainerRuntimeStatus(
                name: c.name,
                ready: false,
                image: c.image ?? "",
                imageID: "",
                containerID: "",
                waitingReason: waitingReason
            )
        }

        let failed = PodRuntimeStatus(
            podUID: uid,
            phase: phase,
            podIP: nil,
            containerStatuses: containers.map(makeFailedStatus),
            initContainerStatuses: initContainers.map(makeFailedStatus),
            startTime: Date()
        )
        try await updatePodStatus(pod: pod, runtimeStatus: failed)
    }

    /// Returns true if the error represents an image pull failure.
    private func isImagePullError(_ error: Error) -> Bool {
        if case PodRuntimeError.imagePullFailed = error { return true }
        // Also match string representation for errors wrapped further up
        let desc = "\(error)"
        return desc.contains("imagePullFailed") || desc.contains("ErrImagePull")
            || desc.contains("image pull") || desc.contains("pull image")
    }

    private func buildPodStatusBody(pod: core.v1.Pod, runtimeStatus: PodRuntimeStatus, resourceVersion: String) throws -> Data {
        let namespace = pod.metadata?.namespace ?? "default"
        let name = pod.metadata?.name ?? ""
        let now = iso8601String(Date())

        // H3/H2: Determine whether all init containers completed successfully.
        // An init container is "completed" when it has a terminated exit code of 0.
        // If there are no init containers, initialization is trivially complete.
        let initContainersCompleted: Bool = {
            let inits = runtimeStatus.initContainerStatuses
            guard !inits.isEmpty else { return true }
            return inits.allSatisfy { cs in
                // Must have terminatedExitCode == 0 and no waitingReason (not stuck in image pull etc.)
                cs.waitingReason == nil && cs.terminatedExitCode != nil && cs.terminatedExitCode == 0
            }
        }()

        // H2: If any init container failed (non-zero exit or waiting), determine if init is still in progress
        // vs definitively failed. "In progress" = at least one init container has no terminatedExitCode and no waitingReason.
        let initFailed: Bool = {
            let inits = runtimeStatus.initContainerStatuses
            guard !inits.isEmpty else { return false }
            return inits.contains { cs in
                // Failed = terminated with non-zero exit, or stuck waiting (e.g. ErrImagePull)
                (cs.terminatedExitCode != nil && cs.terminatedExitCode != 0) || cs.waitingReason != nil
            }
        }()

        func buildContainerStatusEntry(_ cs: ContainerRuntimeStatus, isInitContainer: Bool = false) -> [String: Any] {
            var stateDict: [String: Any] = [:]
            // H2: Main containers that haven't started yet because init containers are still
            // running or have failed should show state.waiting/PodInitializing, not
            // state.terminated/Completed. This matches real kubelet behavior.
            if !isInitContainer && !initContainersCompleted {
                stateDict["waiting"] = [
                    "reason": "PodInitializing",
                ] as [String: Any]
            }
            // state (running/waiting/terminated) is independent of readiness.
            // Even while a readiness probe is failing the container is still "running",
            // so keep state.running and only set ready to false (same as K8s).
            // This is especially important because once terminated is PUT,
            // the apiserver rejects transitions back to non-terminated (HTTP 422).
            else if let waitingReason = cs.waitingReason {
                // Explicit waiting state (e.g. ErrImagePull from a failed image pull).
                stateDict["waiting"] = [
                    "reason": waitingReason,
                    "message": "container image pull failed",
                ] as [String: Any]
            } else if runtimeStatus.phase == "Running", let startedAt = cs.startedAt {
                stateDict["running"] = ["startedAt": iso8601String(startedAt)] as [String: Any]
            } else if cs.lastExitCode != nil, cs.startedAt == nil {
                // Between restarts (not yet started + previous exit info present) = waiting in CrashLoopBackOff
                stateDict["waiting"] = [
                    "reason": "CrashLoopBackOff",
                    "message": "back-off restarting failed container",
                ] as [String: Any]
            } else {
                // Terminal state: use the actual exit code and reason carried by ContainerRuntimeStatus.
                // terminatedReason is set by makeFinalStatus ("Completed" / "Error"); nil falls back to inference.
                // The shim side can override terminatedReason with "OOMKilled" in a future pass.
                let exitCode = cs.terminatedExitCode ?? 0
                let reason = cs.terminatedReason ?? (exitCode == 0 ? "Completed" : "Error")
                // finishedAt: required for a non-null terminated time. This code path has no precise
                // per-container termination timestamp available, so approximate with `now`.
                // A non-null finishedAt is what matters for kubectl/controllers.
                // M8-fix: include startedAt so terminated containers show when they started.
                var terminatedDict: [String: Any] = [
                    "exitCode": Int(exitCode),
                    "reason": reason,
                    "finishedAt": now,
                ]
                if let startedAt = cs.startedAt {
                    terminatedDict["startedAt"] = iso8601String(startedAt)
                }
                stateDict["terminated"] = terminatedDict
            }
            // L4-fix: set the "started" field. Standard kubelet sets started=true when
            // the container is running and there is no startup probe, or the startup probe
            // has succeeded. We have no startup probe distinction yet, so set started=true
            // whenever the container is in the running state.
            let started: Bool = stateDict["running"] != nil

            var entry: [String: Any] = [
                "name": cs.name,
                "ready": containerReadiness[runtimeStatus.podUID]?[cs.name] ?? cs.ready,
                "restartCount": Int(cs.restartCount),
                "image": cs.image,
                "imageID": cs.imageID,
                "containerID": cs.containerID,
                "state": stateDict,
                "started": started,
            ]
            // lastState.terminated: attach previous instance's exit info only after a restart.
            // L2-fix: include startedAt so "kubectl describe" shows when the previous instance started.
            // terminatedReason is passed through as-is so "OOMKilled" from the shim side is preserved.
            if let exitCode = cs.lastExitCode {
                var lastTerminated: [String: Any] = ["exitCode": Int(exitCode), "reason": "Error"]
                if let finishedAt = cs.lastFinishedAt {
                    lastTerminated["finishedAt"] = iso8601String(finishedAt)
                }
                if let startedAt = cs.lastStartedAt {
                    lastTerminated["startedAt"] = iso8601String(startedAt)
                }
                entry["lastState"] = ["terminated": lastTerminated] as [String: Any]
            }
            return entry
        }

        let containerStatuses = runtimeStatus.containerStatuses.map { buildContainerStatusEntry($0, isInitContainer: false) }
        let initContainerStatuses = runtimeStatus.initContainerStatuses.map { buildContainerStatusEntry($0, isInitContainer: true) }

        // H2: If init containers failed/incomplete and phase would be "Succeeded", correct to "Pending".
        // A pod whose init containers haven't all completed cannot be Succeeded.
        let effectivePhase: String
        if !initContainersCompleted && (runtimeStatus.phase == "Succeeded" || runtimeStatus.phase == "Running") {
            effectivePhase = initFailed ? "Failed" : "Pending"
        } else {
            effectivePhase = runtimeStatus.phase
        }

        var statusDict: [String: Any] = [
            "phase": effectivePhase,
            "containerStatuses": containerStatuses,
        ]
        if !initContainerStatuses.isEmpty {
            statusDict["initContainerStatuses"] = initContainerStatuses
        }
        if let podIP = runtimeStatus.podIP {
            statusDict["podIP"] = podIP
            statusDict["podIPs"] = [["ip": podIP] as [String: Any]]
        }
        // hostIP/hostIPs: `kubectl describe pod` shows `Node: <name>/<hostIP>`; without these the
        // IP is blank. NodeNetworkContext carries only the gateway IP, not the node IP, so use the
        // host's primary IPv4 (same source as NodeController/KanataCommand node status).
        let hostIP = primaryIPv4Address() ?? "127.0.0.1"
        statusDict["hostIP"] = hostIP
        statusDict["hostIPs"] = [["ip": hostIP] as [String: Any]]
        if let startTime = runtimeStatus.startTime {
            statusDict["startTime"] = iso8601String(startTime)
        }

        // conditions
        // Ready = Running AND all containers report ready.
        // When readiness probes are configured, evaluate using containerReadiness (probe-driven).
        // When no probe is configured (containerReadiness[uid] == nil), fall back to cs.ready
        // (reported by PodRuntime — false during CrashLoopBackOff, true when actually running).
        // This fixes F-ready: CrashLoopBackOff pods (phase=Running, cs.ready=false) now show Ready=False.
        let uid = runtimeStatus.podUID
        let isRunning = runtimeStatus.phase == "Running"
        let containersReady: Bool
        if let readiness = containerReadiness[uid] {
            // All containers with readiness probes configured are ready and Running
            containersReady = isRunning && readiness.values.allSatisfy { $0 }
        } else {
            // No readiness probes: use cs.ready from PodRuntime (false during CrashLoopBackOff).
            containersReady = isRunning && runtimeStatus.containerStatuses.allSatisfy { $0.ready }
        }
        statusDict["conditions"] = [
            ["type": "Ready", "status": containersReady ? "True" : "False",
             "lastTransitionTime": now] as [String: Any],
            ["type": "ContainersReady", "status": containersReady ? "True" : "False",
             "lastTransitionTime": now] as [String: Any],
            ["type": "Initialized", "status": initContainersCompleted ? "True" : "False",
             "lastTransitionTime": now] as [String: Any],
            ["type": "PodScheduled", "status": "True", "lastTransitionTime": now] as [String: Any],
        ]

        // Even a PUT to the /status subresource overwrites metadata labels/annotations
        // with the body values (K8s PrepareForUpdate behavior).
        // Missing labels cause Service selectors to not match and the endpoint to be excluded.
        // Include existing labels/annotations in metadata, as a real kubelet does.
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
        // F-Job: preserve finalizers through the status write.
        // Like labels/annotations above, a /status PUT here overwrites metadata; omitting
        // finalizers strips them. The Job controller (k8s 1.26+) adds the
        // `batch.kubernetes.io/job-tracking` finalizer to its pods and counts a pod succeeded by
        // observing phase=Succeeded WITH that finalizer present, then removes it + increments
        // .status.succeeded. If kanata strips the finalizer, the controller sees a Succeeded pod
        // without the finalizer, treats it as already-accounted, never increments succeeded, and
        // keeps creating pods forever. Pass through whatever the apiserver currently has, as-is.
        if let finalizers = pod.metadata?.finalizers, !finalizers.isEmpty {
            metadata["finalizers"] = finalizers as [String]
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

        // K8s convention: metadata.name = "<involvedObject.name>.<hex millisecond timestamp>".
        // Append a lowercased reason suffix so events fired within the same millisecond
        // (e.g. Pulled/Created/Started after startPod) don't collide on name. Without this,
        // identical names cause the 2nd/3rd POST to 409 AlreadyExists and be silently dropped
        // by the `try?` callers, so only one reason ever appears in `kubectl describe`.
        let eventName = "\(podName).\(String(UInt64(now.timeIntervalSince1970 * 1000), radix: 16)).\(reason.lowercased())"
        let nowStr = iso8601String(now)

        // SwiftkubeClient's create requires metadata.name in its internal validation,
        // but it is rejected at HTTP request construction time (all requests return badRequest since M3).
        // Use rawRestClient to POST directly, as with Node status PUT.
        //
        // eventTime is a MicroTime type (requires 6-digit microsecond ".000000Z" suffix);
        // sending the second-precision "...Z" from iso8601String causes the API to return 400
        // (same problem seen with M1 Lease).
        // firstTimestamp/lastTimestamp are Time types (second precision), so iso8601String is fine.
        // eventTime is optional, so omit it.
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

    /// Detects unsupported fields listed in README §Out of scope.
    /// Returns a reason string if a problem is found, or nil otherwise.
    func validatePodSpec(_ pod: core.v1.Pod) -> String? {
        guard let spec = pod.spec else { return nil }

        // Static pods (kubeadm-compliant CP) use hostNetwork:true and hostPath (PKI mounts).
        // These are required for CP operation, so they pass validation.
        // Regular Pods continue to fail as before (regression guard).
        let isStaticPod = pod.metadata?.annotations?["kanata.io/static-pod"] == "true"

        // hostNetwork / hostPID / hostIPC checks
        if spec.hostNetwork == true && !isStaticPod { return "hostNetwork is not supported" }
        if spec.hostPID == true { return "hostPID is not supported" }
        if spec.hostIPC == true { return "hostIPC is not supported" }

        // Per-container unsupported fields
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
            // hostPath volumes. Permitted for static pods (PKI mounts etc.).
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

        // Pod-level securityContext
        if let psc = spec.securityContext {
            if psc.seccompProfile != nil { return "pod seccompProfile is not supported" }
            if psc.seLinuxOptions != nil { return "pod seLinuxOptions is not supported" }
        }

        return nil
    }

    // MARK: - ConfigMap volume sync

    /// Periodically re-materializes ConfigMap volumes for all running pods.
    /// Re-writing host-side files is automatically reflected in the pod via virtiofs.
    private func syncConfigMapVolumes() async {
        for (uid, refs) in configMapVolumes {
            for ref in refs {
                do {
                    let cm = try await resolver.cmClient.getConfigMap(
                        namespace: ref.namespace, name: ref.configMapName)
                    try Self.materializeConfigMap(cm, to: ref.volumeDir, items: ref.items)
                } catch {
                    if !ref.optional {
                        logger.warning("PodController: required ConfigMap disappeared during sync",
                                       metadata: ["uid": .string(uid),
                                                  "configMap": .string(ref.configMapName),
                                                  "error": .string("\(error)")])
                    } else {
                        logger.debug("PodController: optional ConfigMap sync failed",
                                     metadata: ["uid": .string(uid),
                                                "configMap": .string(ref.configMapName),
                                                "error": .string("\(error)")])
                    }
                }
            }
        }
    }

    /// Materializes a ConfigMap to a host-side directory.
    /// Mirrors Resolver.materializeConfigMap but without the file-permission step
    /// (files are already created; only content needs updating).
    static func materializeConfigMap(
        _ cm: core.v1.ConfigMap,
        to dir: String,
        items: [core.v1.KeyToPath]?
    ) throws {
        let fm = FileManager.default
        if let existing = try? fm.contentsOfDirectory(atPath: dir) {
            for file in existing {
                try? fm.removeItem(atPath: "\(dir)/\(file)")
            }
        }
        let data = cm.data ?? [:]
        let binaryData = cm.binaryData ?? [:]
        if let items, !items.isEmpty {
            for item in items {
                let dest = "\(dir)/\(item.path)"
                let destDir = (dest as NSString).deletingLastPathComponent
                try FileManager.default.createDirectory(atPath: destDir, withIntermediateDirectories: true)
                if let value = data[item.key] {
                    try value.write(toFile: dest, atomically: true, encoding: .utf8)
                } else if let b64 = binaryData[item.key],
                          let decoded = Data(base64Encoded: b64) {
                    try decoded.write(to: URL(fileURLWithPath: dest), options: .atomic)
                }
            }
        } else {
            for (key, value) in data {
                let dest = "\(dir)/\(key)"
                try value.write(toFile: dest, atomically: true, encoding: .utf8)
            }
            for (key, b64) in binaryData {
                let dest = "\(dir)/\(key)"
                if let decoded = Data(base64Encoded: b64) {
                    try decoded.write(to: URL(fileURLWithPath: dest), options: .atomic)
                }
            }
        }
    }

    // MARK: - Helpers

    /// Returns the name under which the pod is registered in the apiserver.
    /// For static pods (annotation kanata.io/static-pod == "true"), returns the mirror pod name
    /// `<staticPodName>-<nodeName>`; otherwise returns the local name as-is.
    ///
    /// Idempotency: if the name already ends with `-<nodeName>`, the suffix is not appended again.
    /// This prevents a double suffix when handleReadinessChange passes a mirror pod
    /// fetched via getPod to updatePodStatus.
    func apiserverPodName(for pod: core.v1.Pod) -> String? {
        guard let name = pod.metadata?.name else { return nil }
        let isStatic = pod.metadata?.annotations?["kanata.io/static-pod"] == "true"
        guard isStatic else { return name }
        // Already a mirror name (ending with -<nodeName>) — return as-is (idempotent)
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
