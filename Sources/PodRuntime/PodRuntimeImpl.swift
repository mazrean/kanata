// PodRuntimeImpl — concrete implementation of the PodRuntime protocol
//
// Responsibilities:
//   - Holds a PodShimService in-process to launch VMs (in-process mode)
//   - Persists socket/ip files in run-dir (default ~/.kanata/run)
//   - Manages the IP pool from podSubnet (.2 through .254)
//
// The run-dir default is ~/.kanata/run (writable without root).
// When running as root under launchd (M8), change this to /var/run/kanata.
//
// Startup flow (in-process):
//   1. Allocate an IP
//   2. Obtain a ref from VmnetNetworkOwner and create a PodShimService
//   3. Directly await createPodCore to boot the VM
//   4. Start the Exec loopback gRPC server on socketPath
//   5. Persist metadata to run-dir

import Containerization
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import KanataCore
import KanataShimAPI
import Logging
import NIOCore
import NIOPosix
import PodHost
import VmnetSupport
import vmnet

// MARK: - PodRuntimeImpl

public actor PodRuntimeImpl: PodRuntime, ContainerRestarter {
    /// Fixed UID for the gateway pseudo-Pod (single-node backward compatibility).
    /// In multi-node configurations this takes the form "kanata-gateway-<nodeName>",
    /// but the GatewayVM in single-node mode continues to use this value.
    /// Registered in gatewayUIDs so that recoverPods / getPodStatus exclude it from status reports.
    public static let gatewayUID = "kanata-gateway"

    /// Set of UIDs for all gateway VMs that are starting or have started.
    /// Used by getPodStatus / collectMetrics to exclude gateway entries from status reports.
    /// GatewayVM calls registerGatewayUID before calling ensureRunning → startPod.
    private var gatewayUIDs: Set<String> = []

    private let kernelPath: String
    private let artifactsDir: String
    /// Host-side directory containing the kanata-probe binary (e.g. .build/kanata-probe).
    /// PodShimService mounts this into the VM at /run/kanata/bin as a read-only virtiofs share.
    private let probeBinDir: String
    private let runDir: String
    private let podSubnet: String  // e.g. "192.168.200.0"
    /// Cluster DNS server IP used with ClusterFirst (default: 10.96.0.10)
    private let clusterDNS: String
    /// Cluster domain (default: cluster.local)
    private let clusterDomain: String
    let logger: Logger

    // Live shim state
    var runningShims: [String: ShimEntry] = [:]  // uid → entry
    // Set of Pod UIDs whose startPod is in progress.
    // Returns "Pending" while startPod is running to prevent PodController
    // from attempting a double-start when getPodStatus returns nil.
    private var startingPods: Set<String> = []
    // Set of Pod UIDs whose restartPod is in progress. Prevents double-restarts.
    private var restartingPods: Set<String> = []
    // Set of allocated IP addresses
    private var allocatedIPs: Set<String> = []
    // Callbacks to notify PodControllers when a shim exits.
    // Each node's PodController appends its own callback via setExitCallback(_:).
    // On exit, all callbacks are fanned out sequentially; non-owning nodes receive
    // the uid, find no matching pod in their local list, and return harmlessly.
    private var exitCallbacks: [@Sendable (String) async -> Void] = []

    // MARK: - M23 Stage B: in-process pod-host mode

    /// Hint subnet (x.x.x.0) used when creating the vmnet network in in-process mode.
    private let vmnetSubnet: String
    /// Mask used when creating the vmnet network in in-process mode.
    private let vmnetMask: String
    /// The single vmnet network owned per cluster. All pod NATNetworkInterfaces share this ref.
    /// Lazily created on the first call to ensureNetworkOwner(); released exactly once in stopAllPods / deinit.
    /// Stored as AnyObject (VmnetSupport.VmnetNetworkOwner); callers cast it under a macOS 26 availability guard.
    private var networkOwnerBox: AnyObject?
    /// Guard flag against double-release of the network.
    private var networkReleased: Bool = false

    // MARK: - M23 CP convergence fix: dedicated ELG for loopback gRPC
    //
    // A single process hosts N loopback Exec gRPC servers alongside all probe/exec clients.
    // When these compete for grpc-swift's singleton ELG, the ELG saturates on the Nth VM
    // startup, causing probe and host→apiserver clients to time out simultaneously and
    // collapsing the control plane.
    // Solution: run all loopback gRPC (server/exec/probe) on a dedicated ELG isolated from the singleton.
    private var loopbackELGBox: MultiThreadedEventLoopGroup?
    private var loopbackELGShutdown: Bool = false

    /// Returns the EventLoopGroup used by loopback gRPC.
    /// Lazily creates a dedicated MTELG on first call (in-process only).
    public func loopbackEventLoopGroup() -> any EventLoopGroup {
        if let group = loopbackELGBox { return group }
        // Thread count scales with CPU count. Guarantees a minimum of 4 threads on
        // 1-2 core systems while providing saturation headroom as the VM count grows.
        let threads = max(4, ProcessInfo.processInfo.activeProcessorCount)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: threads)
        loopbackELGBox = group
        logger.info("PodRuntime: loopback dedicated ELG created", metadata: ["threads": .stringConvertible(threads)])
        return group
    }

    /// Gracefully shuts down the dedicated loopback ELG exactly once (double-shutdown guard).
    private func shutdownLoopbackELG() {
        guard !loopbackELGShutdown else { return }
        loopbackELGShutdown = true
        if let group = loopbackELGBox {
            logger.info("PodRuntime: releasing loopback dedicated ELG")
            try? group.syncShutdownGracefully()
            loopbackELGBox = nil
        }
    }
    /// Set of Pod UIDs being explicitly stopped in in-process mode. Prevents spurious restarts from onPodExited.
    private var stoppingPods: Set<String> = []
    /// Holds the representative exit code in memory as received from onPodExited
    /// (in-process: received directly rather than via file).
    private var inProcessExitCodes: [String: Int32] = [:]

    public init(
        kernelPath: String,
        artifactsDir: String = ".artifacts",
        probeBinDir: String = ".build/kanata-probe",
        // Default is ~/.kanata/run (writable without root). Change to /var/run/kanata after M8 launchd migration.
        runDir: String = "\(NSHomeDirectory())/.kanata/run",
        podSubnet: String = "192.168.200.0",
        clusterDNS: String = "10.96.0.10",
        clusterDomain: String = "cluster.local",
        // vmnetSubnet/vmnetMask are hints for network creation. Defaults to podSubnet / /24 if not specified.
        vmnetSubnet: String? = nil,
        vmnetMask: String = "255.255.255.0",
        logger: Logger
    ) {
        self.kernelPath = kernelPath
        self.artifactsDir = artifactsDir
        self.probeBinDir = probeBinDir
        self.runDir = runDir
        self.podSubnet = podSubnet
        self.clusterDNS = clusterDNS
        self.clusterDomain = clusterDomain
        self.vmnetSubnet = vmnetSubnet ?? podSubnet
        self.vmnetMask = vmnetMask
        self.logger = logger
    }

    // MARK: - M23 Stage B: cluster network ownership

    /// Lazily creates and owns the cluster's vmnet network. Returns the existing one if already created.
    /// The same ref is shared across all pod NATNetworkInterface(reference:) instances (1 reservation per cluster).
    @available(macOS 26.0, *)
    private func ensureNetworkOwner() throws -> VmnetNetworkOwner {
        if let box = networkOwnerBox as? VmnetNetworkOwner {
            return box
        }
        let owner = try VmnetNetworkOwner.create(subnet: vmnetSubnet, mask: vmnetMask)
        networkOwnerBox = owner
        logger.info(
            "PodRuntime: vmnet network created (cluster-owned)",
            metadata: [
                "hint_subnet": .string(vmnetSubnet),
                "actual_subnet": .string(owner.actualSubnet),
                "actual_gateway": .string(owner.actualGateway)
            ])
        return owner
    }

    /// Returns the subnet actually assigned by vmnet (in ".0" form).
    /// Surface used by Stage C / run-node to generate PKI (SAN/IP). Creates the network if it does not yet exist.
    public func actualSubnet() async -> String? {
        guard #available(macOS 26.0, *) else { return nil }
        do {
            return try ensureNetworkOwner().actualSubnet
        } catch {
            logNetworkOwnerFailure(error, context: "actualSubnet")
            return nil
        }
    }

    /// Returns the gateway IP actually assigned by vmnet (".1"). Stage C surface.
    public func actualGateway() async -> String? {
        guard #available(macOS 26.0, *) else { return nil }
        do {
            return try ensureNetworkOwner().actualGateway
        } catch {
            logNetworkOwnerFailure(error, context: "actualGateway")
            return nil
        }
    }

    /// Logs a VmnetNetworkOwner.create failure without swallowing it, preserving the message
    /// and vmnet_return_t rawValue in the run-node log in full. Surfaces which API
    /// (configuration/set_subnet/create) failed and with what status.
    private func logNetworkOwnerFailure(_ error: Error, context: String) {
        if let vmnetError = error as? VmnetError {
            var metadata: Logger.Metadata = [
                "context": .string(context),
                "hint_subnet": .string(vmnetSubnet),
                "hint_mask": .string(vmnetMask),
                "message": .string(vmnetError.message)
            ]
            if let status = vmnetError.status {
                metadata["status_raw"] = .stringConvertible(status.rawValue)
                metadata["status"] = .string("\(status)")
            }
            logger.error("PodRuntime: vmnet network create failed", metadata: metadata)
        } else {
            logger.error(
                "PodRuntime: vmnet network create failed (non-VmnetError)",
                metadata: [
                    "context": .string(context),
                    "hint_subnet": .string(vmnetSubnet),
                    "hint_mask": .string(vmnetMask),
                    "error": .string("\(error)")
                ])
        }
    }

    // MARK: - setExitCallback

    /// Registers a callback to be invoked when any in-process pod exits.
    /// Each node's PodController calls this once during start(); all registered
    /// callbacks are fanned out on every exit event. A callback that receives a uid
    /// for a pod not on its node will simply find no matching entry and return.
    public func setExitCallback(_ callback: @escaping @Sendable (String) async -> Void) async {
        exitCallbacks.append(callback)
    }

    // MARK: - gatewaySocketPath / registerGatewayUID

    /// Returns the shim socket path for the gateway pseudo-Pod.
    /// Used by GatewayVM to send Exec RPCs directly over UDS.
    /// Non-nil only when the gateway shim has already started.
    ///
    /// Multi-node support: accepts an arbitrary gateway UID via the uid argument.
    /// When uid is omitted for single-node backward compatibility, uses `Self.gatewayUID`.
    public func gatewaySocketPath(uid: String) -> String? {
        guard let entry = runningShims[uid] else { return nil }
        return entry.socketPath
    }

    /// Registers a gateway VM UID.
    /// Used by getPodStatus / collectMetrics to exclude gateway entries from status reports.
    /// Must be called before GatewayVM calls ensureRunning → startPod.
    public func registerGatewayUID(_ uid: String) {
        gatewayUIDs.insert(uid)
    }

    /// Checks whether the gateway pseudo-Pod IP is already allocated, and if not,
    /// adds it to allocatedIPs to prevent double-allocation.
    /// Must be called before GatewayVM calls startPod in ensureRunning.
    public func reserveGatewayIP(_ ip: String) {
        allocatedIPs.insert(ip)
    }

    /// Reserves a fixed IP in the IP pool. Used when an IP is externally predetermined, e.g. for static pods.
    /// Only registers it in allocatedIPs without assigning a new number (same pattern as reserveGatewayIP).
    public func reservePodIP(_ ip: String) async {
        allocatedIPs.insert(ip)
    }

    // MARK: - allocatePodIP / releasePodIP

    public func allocatePodIP(uid: String) async throws -> String {
        try FileManager.default.createDirectory(atPath: runDir, withIntermediateDirectories: true)
        return try allocateIP(uid: uid)
    }

    public func releasePodIP(ip: String) async {
        releaseIP(ip)
    }

    // MARK: - startPod

    public func startPod(pod: PodSpec, nodeContext: NodeNetworkContext) async throws -> PodRuntimeStatus {
        try FileManager.default.createDirectory(atPath: runDir, withIntermediateDirectories: true)

        // Set the in-progress flag so that getPodStatus returns "Pending",
        // preventing a double-start of the same Pod.
        startingPods.insert(pod.uid)
        defer { startingPods.remove(pod.uid) }

        // Use pod.podIP if it was pre-allocated; otherwise allocate a new one.
        // When PodController calls allocatePodIP first to pass the podIP to Resolver,
        // pod.podIP arrives non-empty.
        let ip: String
        if pod.podIP.isEmpty {
            ip = try allocateIP(uid: pod.uid)
        } else {
            // Already registered in allocatedIPs by a prior allocatePodIP call.
            ip = pod.podIP
        }
        let socketPath = "\(runDir)/\(pod.uid).sock"
        let pidFilePath = "\(runDir)/\(pod.uid).pid"

        // Determine whether this is a gateway VM and select the appropriate gateway IP.
        // The gateway VM itself uses owner.actualGateway (.1 = vmnet host bridge).
        // Other pods use nodeContext.gatewayIP (the node's gateway VM IP),
        // so that the pod's Linux default route points to the node's gateway VM
        // and nft prerouting DNAT is applied correctly (ADR-0005 / N-0 design).
        let isGatewayPod = gatewayUIDs.contains(pod.uid)

        logger.info(
            "PodRuntime: starting pod",
            metadata: [
                "uid": .string(pod.uid),
                "ip": .string(ip),
                "socket": .string(socketPath),
                "mode": .string("in-process"),
                "is_gateway": .stringConvertible(isGatewayPod),
                "node_gateway_ip": .string(nodeContext.gatewayIP),
                "node_gateway_uid": .string(nodeContext.gatewayUID)
            ])

        guard #available(macOS 26.0, *) else {
            releaseIP(ip)
            throw PodRuntimeError.shimLaunchFailed(uid: pod.uid, reason: "in-process mode requires macOS 26+")
        }
        let service: PodHost.PodShimService
        let serverTask: Task<Void, Never>
        let bootTime: Date
        do {
            (service, serverTask, bootTime) = try await bootInProcess(
                uid: pod.uid, pod: pod, assignedIP: ip, socketPath: socketPath,
                nodeContext: nodeContext, isGatewayPod: isGatewayPod
            )
        } catch let pullErr as PodHost.ImagePullError {
            releaseIP(ip)
            throw PodRuntimeError.imagePullFailed(image: pullErr.image, reason: "\(pullErr.cause)")
        } catch let initErr as PodHost.InitContainerFailedError {
            // M3 fix: when an init container fails and restartPolicy allows restart,
            // enter the CrashLoopBackOff cycle instead of throwing (which would cause
            // PodController.failPod to permanently mark the pod as Failed).
            let shouldRestart: Bool
            switch pod.restartPolicy {
            case .always: shouldRestart = true
            case .onFailure: shouldRestart = true  // init container failed (non-zero exit)
            case .never: shouldRestart = false
            }

            if shouldRestart {
                logger.info(
                    "PodRuntime: init container failed, scheduling restart",
                    metadata: [
                        "uid": .string(pod.uid),
                        "container": .string(initErr.containerName),
                        "exit_code": .stringConvertible(initErr.exitCode),
                        "restartPolicy": .string(pod.restartPolicy.rawValue)
                    ])

                let now = Date()
                // Record the init container exit code so getPodStatus can report it.
                inProcessExitCodes[pod.uid] = initErr.exitCode

                // Create an entry with no service (dead on arrival) to represent the failed pod.
                let entry = ShimEntry(
                    uid: pod.uid,
                    socketPath: socketPath,
                    pidFilePath: pidFilePath,
                    assignedIP: ip,
                    bootTime: now,
                    pod: pod,
                    lastExitCode: initErr.exitCode,
                    lastFinishedAt: now,
                    lastStartedAt: now,
                    nodeContext: nodeContext
                )
                runningShims[pod.uid] = entry

                // Remove from startingPods before triggerRestart so that triggerRestart's
                // guard (!startingPods.contains(uid)) does not bail out immediately.
                startingPods.remove(pod.uid)
                // Trigger the restart mechanism (handles backoff, restartCount).
                await triggerRestart(uid: pod.uid)

                // Return a backoff status to the caller so PodController PUTs the correct state.
                let updated = runningShims[pod.uid] ?? entry
                return makeBackoffStatus(entry: updated)
            }

            // restartPolicy=Never: throw initContainerFailed so PodController marks it as Failed
            // with the correct container name and exit code (not shimLaunchFailed, which loses the exit code).
            releaseIP(ip)
            throw PodRuntimeError.initContainerFailed(
                uid: pod.uid, containerName: initErr.containerName, exitCode: initErr.exitCode)
        } catch {
            releaseIP(ip)
            throw PodRuntimeError.shimLaunchFailed(uid: pod.uid, reason: "in-process boot: \(error)")
        }

        // Persist metadata (retained so recoverPods can read the gateway IP etc.).
        persistMeta(uid: pod.uid, ip: ip, socketPath: socketPath, pidFilePath: pidFilePath, pod: pod)

        let entry = ShimEntry(
            uid: pod.uid,
            socketPath: socketPath,
            pidFilePath: pidFilePath,
            assignedIP: ip,
            bootTime: bootTime,
            pod: pod,
            inProcessService: InProcessServiceBox(service),
            serverTask: serverTask,
            nodeContext: nodeContext
        )
        runningShims[pod.uid] = entry

        logger.info(
            "PodRuntime: pod running (in-process)",
            metadata: [
                "uid": .string(pod.uid),
                "ip": .string(ip)
            ])
        return makeRunningStatus(pod: pod, ip: ip, bootTime: bootTime)
    }

    // MARK: - stopPod

    public func stopPod(uid: String, gracePeriod: Duration) async throws {
        guard let entry = runningShims[uid] else {
            throw PodRuntimeError.podNotFound(uid: uid)
        }

        logger.info(
            "PodRuntime: stopping pod",
            metadata: [
                "uid": .string(uid),
                "grace": .string("\(gracePeriod)"),
                "mode": .string("in-process")
            ])

        let graceSeconds = UInt32((gracePeriod.components.seconds).clamped(to: 0...3600))

        // Explicit-stop flag: prevents spurious restarts triggered by onPodExited.
        stoppingPods.insert(uid)
        defer { stoppingPods.remove(uid) }

        if #available(macOS 26.0, *), let svc = entry.inProcessService?.serviceIfAvailable {
            // Strict ordering: VM before network. requestStop halts the VM
            // (injected path — CFRelease is not called on the ref here).
            //
            // M11/M12 fix: wrap requestStop in a hard timeout so pod deletion never
            // hangs indefinitely. The timeout = gracePeriod + 5s safety margin covers
            // SIGTERM wait + SIGKILL + pod.stop(). If requestStop is still stuck after
            // the deadline (e.g. hung vminitd or VM), we abandon it and proceed to
            // cleanup. The VM process will be reaped when its resources are released.
            let hardTimeoutSeconds = UInt64(graceSeconds) + 5
            let hardTimeoutNS = hardTimeoutSeconds * 1_000_000_000
            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        await svc.requestStop(gracePeriodSeconds: graceSeconds)
                    }
                    group.addTask {
                        try await Task.sleep(nanoseconds: hardTimeoutNS)
                        throw CancellationError()
                    }
                    // Wait for the first task to finish (either requestStop completes
                    // or the timeout fires). Cancel the remaining task.
                    try await group.next()
                    group.cancelAll()
                }
            } catch is CancellationError {
                logger.warning(
                    "PodRuntime: stopPod hard timeout expired — forcing cleanup",
                    metadata: [
                        "uid": .string(uid),
                        "hard_timeout_seconds": .stringConvertible(hardTimeoutSeconds)
                    ])
            } catch {
                logger.warning(
                    "PodRuntime: stopPod requestStop error — proceeding to cleanup",
                    metadata: [
                        "uid": .string(uid),
                        "error": .string("\(error)")
                    ])
            }
        }
        // Stop the Exec loopback server.
        entry.serverTask?.cancel()
        cleanup(entry: entry)

        // Blob GC: best-effort sweep of orphaned blobs when no pods are starting.
        // Failures emit a warning only — Pod deletion itself is considered successful.
        // M9 candidate: migrate to a high/low watermark approach similar to imageGCHigh/Low.
        if startingPods.isEmpty {
            await performBlobGC()
        }
    }

    // MARK: - getPodStatus

    public func getPodStatus(uid: String) async throws -> PodRuntimeStatus? {
        // Return "Pending" while startPod is in progress to prevent PodController double-starts.
        if startingPods.contains(uid) {
            return PodRuntimeStatus(podUID: uid, phase: "Pending", containerStatuses: [])
        }

        guard let entry = runningShims[uid] else {
            // In-process mode: reconnection is not possible — return nil and let PodController recreate.
            return nil
        }

        // Fix 7: when a restart is in progress and the new VM service is already alive
        // (e.g. directRestart has booted a new VM but restartingPods was not yet cleared),
        // report Pending so PodController does not see stale Running state.
        if restartingPods.contains(uid) && entry.isAlive {
            return PodRuntimeStatus(podUID: uid, phase: "Pending", containerStatuses: [])
        }

        guard entry.isAlive else {
            // If a restart is in progress (backoff wait or VM re-spawn), return CrashLoopBackOff state.
            // Falling through to terminal cleanup here would cause the Pod to disappear during backoff.
            // In K8s, a CrashLoopBackOff Pod stays at phase=Running with containers not-ready while
            // restartCount increments. Returning a status with restartCount / lastState lets
            // PodController PUT it to K8s so kubectl can observe it.
            // (Backoff windows of 10–300s are long enough to guarantee the PUT lands.)
            if restartingPods.contains(uid) {
                return makeBackoffStatus(entry: entry)
            }
            // VM has exited. Retrieve the exit code.
            // In-process: take the representative exit code from memory as received via onPodExited.
            let exitCode: Int32
            if let code = inProcessExitCodes[uid] {
                exitCode = code
            } else {
                // Not in memory — unknown, so treat as successful exit.
                exitCode = 0
            }
            logger.info(
                "PodRuntime: pod exited",
                metadata: [
                    "uid": .string(uid), "exit_code": "\(exitCode)",
                    "mode": .string("in-process")
                ])

            // Decide whether to restart or return a terminal state based on restartPolicy.
            let shouldRestart: Bool
            switch entry.pod.restartPolicy {
            case .always:
                shouldRestart = true
            case .onFailure:
                shouldRestart = exitCode != 0
            case .never:
                shouldRestart = false
            }

            if shouldRestart && !restartingPods.contains(uid) {
                // Fix 6: backoff deadline guard — if the backoff window has not expired yet
                // (e.g. getPodStatus is called repeatedly while a scheduled restart is pending),
                // return CrashLoopBackOff without re-triggering another restart.
                if let deadline = entry.backoffDeadline, deadline > Date() {
                    return makeBackoffStatus(entry: entry)
                }
                logger.info(
                    "PodRuntime: shim exited, scheduling restart",
                    metadata: [
                        "uid": .string(uid),
                        "restartPolicy": .string(entry.pod.restartPolicy.rawValue)
                    ])
                // Record the previous instance's exit info in the entry as lastState.
                var mutableEntry = entry
                mutableEntry.lastExitCode = exitCode
                mutableEntry.lastFinishedAt = Date()
                mutableEntry.lastStartedAt = entry.bootTime
                runningShims[uid] = mutableEntry
                // triggerRestart manages restartCount/backoff itself (increments restartCount by 1).
                await triggerRestart(uid: uid)
                // Return CrashLoopBackOff state using the entry with the updated restartCount.
                let updated = runningShims[uid] ?? mutableEntry
                return makeBackoffStatus(entry: updated)
            }

            let finalPhase = exitCode == 0 ? "Succeeded" : "Failed"
            let finalStatus = makeFinalStatus(
                pod: entry.pod, ip: entry.assignedIP,
                bootTime: entry.bootTime, phase: finalPhase,
                exitCode: exitCode,
                lastInitExitCode: entry.lastInitExitCode,
                lastInitContainerName: entry.lastInitContainerName)
            cleanup(entry: entry)
            return finalStatus
        }

        // Fetch status for a live pod. In-process path calls the service directly.
        let statusResp: ShimV1_StatusResponse?
        if #available(macOS 26.0, *), let svc = entry.inProcessService?.serviceIfAvailable {
            statusResp = svc.statusCore()
        } else {
            statusResp = nil
        }
        guard let statusResp else { return nil }

        return statusFromResponse(
            statusResp, pod: entry.pod, ip: entry.assignedIP,
            bootTime: entry.bootTime, restartCount: Int32(entry.restartCount),
            lastExitCode: entry.lastExitCode, lastFinishedAt: entry.lastFinishedAt,
            lastStartedAt: entry.lastStartedAt)
    }

    // MARK: - stopAllPods

    public func stopAllPods(gracePeriodSeconds: UInt32) async {
        let uids = Array(runningShims.keys)

        if !uids.isEmpty {
            logger.info(
                "PodRuntime: stopping all pods on shutdown",
                metadata: ["count": .stringConvertible(uids.count)])

            // Stop all pods concurrently.
            // Order: StopPod RPC → grace wait → SIGTERM. SIGKILL is avoided to prevent vmnet leaks.
            let capturedLogger = logger
            await withTaskGroup(of: Void.self) { group in
                for uid in uids {
                    group.addTask {
                        do {
                            try await self.stopPod(uid: uid, gracePeriod: .seconds(Int64(gracePeriodSeconds)))
                        } catch {
                            capturedLogger.warning(
                                "PodRuntime: stopAllPods: stopPod failed",
                                metadata: ["uid": .string(uid), "error": "\(error)"])
                        }
                    }
                }
                await group.waitForAll()
            }
            logger.info("PodRuntime: all pods stopped")
        }

        // M23 Stage B: release the cluster-owned vmnet network exactly once after all pod VMs have stopped.
        // (Strict ordering: VM before network. Each pod is on the injected path and does not CFRelease the ref.)
        releaseClusterNetwork()

        // M23 CP convergence fix: release the dedicated loopback ELG after all pod VMs and network are released.
        shutdownLoopbackELG()
    }

    /// Releases the cluster-owned vmnet network exactly once (double-release guard).
    private func releaseClusterNetwork() {
        guard !networkReleased else { return }
        networkReleased = true
        if #available(macOS 26.0, *), let owner = networkOwnerBox as? VmnetNetworkOwner {
            logger.info("PodRuntime: releasing cluster vmnet network (once)")
            owner.release()
        }
        networkOwnerBox = nil
    }

    // MARK: - recoverPods

    public func recoverPods() async throws -> [PodRuntimeStatus] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: runDir) else { return [] }

        // In in-process mode, pod VMs share the lifetime of the run-node process,
        // so no live pods exist after a process restart.
        // Sweep any remaining *.meta / *.sock / *.exit orphans and return empty.
        // PodController will recreate all pods from desired state (apiserver Pods).
        if let contents = try? fm.contentsOfDirectory(atPath: runDir) {
            for file in contents
            where file.hasSuffix(".meta") || file.hasSuffix(".sock") || file.hasSuffix(".exit")
                || file.hasSuffix(".pid") || file.hasSuffix(".ready") {
                try? fm.removeItem(atPath: "\(runDir)/\(file)")
            }
        }
        logger.info("PodRuntime: in-process mode — no pod reattach; pods will be recreated from desired state")
        return []
    }

    // MARK: - findPodUID

    /// Returns the UID of a running pod that contains the specified container name.
    /// Used by APIServerProxy to identify the apiserver pod for exec-based tunneling.
    public func findPodUID(containerName: String) -> String? {
        runningShims.values.first { entry in
            entry.pod.containers.contains { $0.name == containerName }
        }?.uid
    }

    /// Returns the UID of the running pod with the specified pod IP.
    /// Used by HostPortProxy for endpoint pod IP → pod UID conversion (B2a DI closure).
    public func findPodUIDByIP(_ ip: String) -> String? {
        runningShims.values.first { $0.assignedIP == ip }?.uid
    }

    /// Returns the first app container name of the running pod with the specified pod IP.
    /// Used by HostPortProxy to determine the container name for exec.
    public func findPodContainerNameByIP(_ ip: String) -> String? {
        guard let entry = runningShims.values.first(where: { $0.assignedIP == ip }) else { return nil }
        return entry.pod.containers.first?.name
    }

    // MARK: - M23 Stage B: in-process pod startup

    /// Starts a single pod VM in in-process mode.
    /// - Creates a PodShimService injected with the cluster-owned vmnet ref
    /// - Starts the Exec loopback gRPC server on socketPath (preserves the Exec path for GatewayVM / KubeletServer)
    /// - Directly awaits createPodCore to boot the VM
    /// Returns: (service, serverTask, bootTime)
    ///
    /// Gateway IP selection rules (ADR-0005 / N-0):
    ///   isGatewayPod=true  → owner.actualGateway (.1 = vmnet host bridge)
    ///                         The gateway VM routes its default route to .1 so that
    ///                         internet egress flows through macOS vmnet NAT.
    ///   isGatewayPod=false → nodeContext.gatewayIP (the node's gateway VM IP)
    ///                         The pod VM's Linux default route points to the gateway VM,
    ///                         so ClusterIP-bound packets hit the gateway VM's nft prerouting DNAT.
    @available(macOS 26.0, *)
    private func bootInProcess(
        uid: String, pod: PodSpec, assignedIP: String, socketPath: String,
        nodeContext: NodeNetworkContext, isGatewayPod: Bool
    ) async throws -> (PodHost.PodShimService, Task<Void, Never>, Date) {
        let owner = try ensureNetworkOwner()
        let refBox = owner.makeRefBox()

        // Gateway IP selection:
        //   gateway VM itself / useHostGateway=true (CP static pod) → host bridge (.1 / ::1)
        //   all other pods → node's gateway VM IP
        // When a CP static pod uses the host bridge, vmnet DHCP correctly registers
        // the MAC→IP mapping, allowing direct ARP/TCP access from the host (APIServerProxy, etc.).
        let vmnetGateway = (isGatewayPod || nodeContext.useHostGateway) ? owner.actualGateway : nodeContext.gatewayIP

        // IPv6 gateway selection (parallel to IPv4 logic above):
        //   gateway VM itself / useHostGateway=true → owner.actualIPv6Gateway (prefix::1, host bridge side)
        //   all other pods               → nodeContext.gatewayIPv6 (explicit override), or, when unset,
        //                                   dynamically derived from the node's gateway VM IPv4
        //                                   (nodeContext.gatewayIP) and owner.actualIPv6Prefix.
        //
        // Dynamic derivation is required because owner.actualIPv6Prefix is only known after the
        // vmnet network is created (lazy), so a NodeNetworkContext built at PodController init time
        // (KanataCommand/GatewayVM) cannot inject gatewayIPv6 statically. Deriving here keeps the
        // gateway VM's IPv6 consistent: gateway IPv6 == podIPv6(gateway IPv4, prefix).
        // When the vmnet network has no IPv6 prefix, every branch yields nil and the nil propagates
        // to VmnetSource so the pod boots in IPv4-only mode (full backward compatibility).
        let vmnetIPv6Gateway: String?
        if isGatewayPod || nodeContext.useHostGateway {
            vmnetIPv6Gateway = owner.actualIPv6Gateway
        } else {
            vmnetIPv6Gateway =
                nodeContext.gatewayIPv6
                ?? KanataCore.IPv6Deriver.podIPv6(ipv4: nodeContext.gatewayIP, prefix: owner.actualIPv6Prefix)
        }

        // onPodExited: called when all app containers in the VM have exited (naturally or via crash).
        // Unless the pod is being explicitly stopped (stoppingPods), forwards to exitCallback for reconcile → restart judgment.
        let weakSelf = self
        let service = PodHost.PodShimService(
            podUID: uid,
            socketPath: socketPath,
            logger: logger,
            injectedVmnetSource: .injected(
                ref: refBox,
                subnet: owner.actualSubnet,
                gateway: vmnetGateway,
                ipv6Gateway: vmnetIPv6Gateway
            ),
            inProcess: true,
            onPodExited: { code in
                Task { await weakSelf.handleInProcessExit(uid: uid, exitCode: code) }
            }
        )

        // Exec loopback gRPC server: listens on socketPath and accepts existing UDS gRPC
        // clients from GatewayVM/KubeletServer (Exec/Status/...) unchanged.
        // M23 CP convergence fix: run on the dedicated loopback ELG to avoid competing for the singleton ELG.
        if loopbackELGBox == nil { _ = loopbackEventLoopGroup() }  // ensure it is created
        let serverELG = loopbackELGBox!
        try? FileManager.default.removeItem(atPath: socketPath)
        let capturedLogger = logger
        let serverTask = Task<Void, Never> {
            let server = GRPCServer(
                transport: .http2NIOPosix(
                    address: .unixDomainSocket(path: socketPath),
                    transportSecurity: .plaintext,
                    eventLoopGroup: serverELG
                ),
                services: [service]
            )
            do {
                try await server.serve()
            } catch {
                if !Task.isCancelled {
                    capturedLogger.warning(
                        "PodRuntime: in-process loopback server stopped",
                        metadata: ["uid": .string(uid), "error": "\(error)"])
                }
            }
        }

        // Direct createPodCore call (boots the VM in-process without going through the loopback).
        let req = makeCreatePodRequest(pod: pod, assignedIP: assignedIP)
        let resp = try await service.createPodCore(request: req)
        let bootTime = Date(timeIntervalSince1970: TimeInterval(resp.bootTime))
        return (service, serverTask, bootTime)
    }

    /// Called when an in-process pod exits naturally or crashes (onPodExited → here).
    /// No-ops if the pod is being explicitly stopped; otherwise evaluates restartPolicy
    /// and propagates restart or terminal state via exitCallback.
    private func handleInProcessExit(uid: String, exitCode: Int32) async {
        // No-op if the pod is being explicitly stopped (stopPod will handle cleanup).
        guard !stoppingPods.contains(uid) else { return }
        guard let entry = runningShims[uid] else { return }

        inProcessExitCodes[uid] = exitCode
        logger.info(
            "PodRuntime: in-process pod exited",
            metadata: ["uid": .string(uid), "exit_code": "\(exitCode)"])

        // Evaluate restartPolicy.
        let shouldRestart: Bool
        switch entry.pod.restartPolicy {
        case .always: shouldRestart = true
        case .onFailure: shouldRestart = exitCode != 0
        case .never: shouldRestart = false
        }

        if shouldRestart && !restartingPods.contains(uid) {
            var mutableEntry = entry
            mutableEntry.lastExitCode = exitCode
            mutableEntry.lastFinishedAt = Date()
            mutableEntry.lastStartedAt = entry.bootTime
            runningShims[uid] = mutableEntry
            await triggerRestart(uid: uid)
        }
        // Notify all PodControllers of the state change (re-evaluation of Succeeded/Failed/backoff).
        // Non-owning nodes will not find the uid in their pod list and return harmlessly.
        for cb in exitCallbacks { await cb(uid) }
    }

    // MARK: - Private: gRPC calls

    /// Builds a CreatePod RPC request. Shared between the shim spawn path and the in-process path.
    private func makeCreatePodRequest(pod: PodSpec, assignedIP: String) -> ShimV1_CreatePodRequest {
        var req = ShimV1_CreatePodRequest()
        req.podUID = pod.uid
        req.podName = pod.name
        req.namespace = pod.namespace
        req.assignedIP = assignedIP
        req.kernelPath = pod.kernelPathOverride ?? kernelPath
        req.artifactsDir = artifactsDir
        req.probeBinDir = probeBinDir

        func toShimSpec(_ container: ContainerSpec) -> ShimV1_ContainerSpec {
            var spec = ShimV1_ContainerSpec()
            spec.id = container.name
            spec.image = container.image
            spec.command = container.command
            spec.args = container.args
            spec.env = container.env.map { "\($0.key)=\($0.value)" }
            spec.cpuMilli = Int64(pod.cpus) * 1000
            spec.memoryBytes = pod.memoryBytes
            spec.volumeMounts = container.volumeMounts.map { vm in
                var mount = ShimV1_VolumeMount()
                mount.name = vm.volumeName
                mount.mountPath = vm.mountPath
                mount.readOnly = vm.readOnly
                mount.subPath = vm.subPath ?? ""
                return mount
            }
            return spec
        }

        req.initContainers = pod.initContainers.map(toShimSpec)
        req.containers = pod.containers.map(toShimSpec)
        req.volumes = pod.volumes.map { volume in
            var vs = ShimV1_VolumeSpec()
            vs.name = volume.name
            vs.hostPath = volume.hostPath
            vs.readOnly = volume.readOnly
            return vs
        }
        req.runDir = runDir

        var shimDNS = ShimV1_DNSConfig()
        shimDNS.policy = pod.dnsPolicy.rawValue
        shimDNS.nameservers = pod.dnsConfig.nameservers
        shimDNS.searches = pod.dnsConfig.searches
        shimDNS.options = pod.dnsConfig.options
        shimDNS.clusterDNS = clusterDNS
        shimDNS.clusterDomain = clusterDomain
        req.dnsConfig = shimDNS
        // VM hostname: use the resolved hostname from PodSpec (spec.hostname or metadata.name).
        // StatefulSet pods get their ordinal name (e.g. "web-0") instead of the VM UUID.
        req.hostname = pod.hostname.isEmpty ? pod.name : pod.hostname
        return req
    }

    // MARK: - Internal: for testing

    /// Accessor that lets tests verify allocatedIPs is correctly rebuilt after recoverPods.
    internal var allocatedIPsForTesting: Set<String> { allocatedIPs }

    /// Test hook for verifying the rootfs deletion scope of cleanup().
    /// Production code goes through cleanup(entry:); do not call this method directly.
    internal func cleanupForTesting(uid: String, pod: PodSpec, socketPath: String, pidFilePath: String) {
        let dummyEntry = ShimEntry(
            uid: uid,
            socketPath: socketPath,
            pidFilePath: pidFilePath,
            assignedIP: "",
            bootTime: Date(),
            pod: pod
        )
        cleanup(entry: dummyEntry)
    }

    // MARK: - Private: IP management

    private func allocateIP(uid: String) throws -> String {
        let parts = podSubnet.components(separatedBy: ".")
        guard parts.count == 4 else {
            throw PodRuntimeError.ipAllocationFailed(uid: uid)
        }
        let prefix = parts.prefix(3).joined(separator: ".")
        // Reserve .1=host bridge, .2=apiserver, .3=etcd, .4=coreDNS, .5=gateway VM,
        // and allocate .6–.199 for pods (.200–.250 reserved for LoadBalancer VIP pool).
        for index in 6...199 {
            let candidate = "\(prefix).\(index)"
            if !allocatedIPs.contains(candidate) {
                allocatedIPs.insert(candidate)
                return candidate
            }
        }
        throw PodRuntimeError.ipAllocationFailed(uid: uid)
    }

    private func releaseIP(_ ip: String) {
        allocatedIPs.remove(ip)
    }

    // MARK: - Private: metadata persistence

    private func persistMeta(
        uid: String, ip: String, socketPath: String, pidFilePath: String, pod: PodSpec,
        restartCount: Int = 0, backoffSeconds: Double = 10.0,
        lastExitCode: Int32? = nil, lastFinishedAt: Date? = nil,
        lastStartedAt: Date? = nil
    ) {
        let metaPath = "\(runDir)/\(uid).meta"

        func toContainerJSON(_ container: ContainerSpec) -> [String: Any] {
            let vmJSON: [[String: Any]] = container.volumeMounts.map { vm in
                var entry: [String: Any] = ["volumeName": vm.volumeName, "mountPath": vm.mountPath, "readOnly": vm.readOnly]
                if let sp = vm.subPath { entry["subPath"] = sp }
                return entry
            }
            return [
                "name": container.name,
                "image": container.image,
                "command": container.command,
                "args": container.args,
                "env": container.env.map { "\($0.key)=\($0.value)" },
                "volumeMounts": vmJSON
            ] as [String: Any]
        }

        let volumesJSON: [[String: Any]] = pod.volumes.map { volume in
            ["name": volume.name, "hostPath": volume.hostPath, "readOnly": volume.readOnly]
        }
        var dict: [String: Any] = [
            "uid": uid,
            "namespace": pod.namespace,
            "name": pod.name,
            "ip": ip,
            "socketPath": socketPath,
            "pidFilePath": pidFilePath,
            "initContainers": pod.initContainers.map(toContainerJSON),
            "containers": pod.containers.map(toContainerJSON),
            "volumes": volumesJSON,
            "restartPolicy": pod.restartPolicy.rawValue,
            // Restart state. Persists restartCount/backoff across kanata restarts for CrashLoopBackOff.
            "restartCount": restartCount,
            "backoffSeconds": backoffSeconds
        ]
        if let lastExitCode { dict["lastExitCode"] = Int(lastExitCode) }
        if let lastFinishedAt { dict["lastFinishedAt"] = lastFinishedAt.timeIntervalSince1970 }
        if let lastStartedAt { dict["lastStartedAt"] = lastStartedAt.timeIntervalSince1970 }
        if let kpo = pod.kernelPathOverride { dict["kernelPathOverride"] = kpo }
        if !pod.hostname.isEmpty { dict["hostname"] = pod.hostname }
        if let data = try? JSONSerialization.data(withJSONObject: dict) {
            try? data.write(to: URL(fileURLWithPath: metaPath))
        }
    }

    private struct ShimMeta {
        let uid: String
        let ip: String
        let socketPath: String
        let pidFilePath: String
        let pod: PodSpec
        let restartCount: Int
        let backoffSeconds: Double
        let lastExitCode: Int32?
        let lastFinishedAt: Date?
        let lastStartedAt: Date?
    }

    private func readMeta(path: String) -> ShimMeta? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
            let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let uid = dict["uid"] as? String,
            let ip = dict["ip"] as? String,
            let socketPath = dict["socketPath"] as? String,
            let pidFilePath = dict["pidFilePath"] as? String
        else { return nil }

        let namespace = dict["namespace"] as? String ?? "default"
        let name = dict["name"] as? String ?? uid

        func parseContainerSpec(_ raw: [[String: Any]]) -> [ContainerSpec] {
            raw.compactMap { container -> ContainerSpec? in
                guard let cname = container["name"] as? String,
                    let image = container["image"] as? String
                else { return nil }
                let command = container["command"] as? [String] ?? []
                let args = container["args"] as? [String] ?? []
                let envPairs = container["env"] as? [String] ?? []
                let env = Dictionary(
                    uniqueKeysWithValues: envPairs.compactMap { pair -> (String, String)? in
                        let parts = pair.split(separator: "=", maxSplits: 1)
                        guard parts.count == 2 else { return nil }
                        return (String(parts[0]), String(parts[1]))
                    })
                let vmRaw = container["volumeMounts"] as? [[String: Any]] ?? []
                let volumeMounts = vmRaw.compactMap { vm -> ContainerVolumeMount? in
                    guard let vn = vm["volumeName"] as? String,
                        let mp = vm["mountPath"] as? String
                    else { return nil }
                    return ContainerVolumeMount(
                        volumeName: vn,
                        mountPath: mp,
                        readOnly: vm["readOnly"] as? Bool ?? false,
                        subPath: vm["subPath"] as? String
                    )
                }
                return ContainerSpec(
                    name: cname, image: image, command: command, args: args,
                    env: env, volumeMounts: volumeMounts
                )
            }
        }

        let initContainers = parseContainerSpec(dict["initContainers"] as? [[String: Any]] ?? [])
        let containers = parseContainerSpec(dict["containers"] as? [[String: Any]] ?? [])

        let volumes: [VolumeSpec] = (dict["volumes"] as? [[String: Any]] ?? []).compactMap { volume in
            guard let vname = volume["name"] as? String,
                let hp = volume["hostPath"] as? String
            else { return nil }
            return VolumeSpec(name: vname, hostPath: hp, readOnly: volume["readOnly"] as? Bool ?? false)
        }

        let restartPolicy: RestartPolicy
        switch dict["restartPolicy"] as? String ?? "Always" {
        case "OnFailure": restartPolicy = .onFailure
        case "Never": restartPolicy = .never
        default: restartPolicy = .always
        }

        let kernelPathOverride = dict["kernelPathOverride"] as? String
        let hostname = dict["hostname"] as? String ?? name

        let pod = PodSpec(
            uid: uid, namespace: namespace, name: name,
            initContainers: initContainers, containers: containers, volumes: volumes,
            restartPolicy: restartPolicy,
            kernelPathOverride: kernelPathOverride,
            hostname: hostname
        )
        let restartCount = dict["restartCount"] as? Int ?? 0
        let backoffSeconds = dict["backoffSeconds"] as? Double ?? 10.0
        let lastExitCode = (dict["lastExitCode"] as? Int).map { Int32($0) }
        let lastFinishedAt = (dict["lastFinishedAt"] as? Double).map { Date(timeIntervalSince1970: $0) }
        let lastStartedAt = (dict["lastStartedAt"] as? Double).map { Date(timeIntervalSince1970: $0) }

        return ShimMeta(
            uid: uid, ip: ip, socketPath: socketPath, pidFilePath: pidFilePath, pod: pod,
            restartCount: restartCount, backoffSeconds: backoffSeconds,
            lastExitCode: lastExitCode, lastFinishedAt: lastFinishedAt,
            lastStartedAt: lastStartedAt)
    }

    // MARK: - Private: status helpers

    /// Real OCI image identifiers ("<ref>@<digest>") captured by the shim at pull time, keyed by
    /// container name. Empty when the in-process service is unavailable. Used so terminal/backoff
    /// status reflects the real digest instead of the synthetic placeholder.
    private func imageIDs(for entry: ShimEntry) -> [String: String] {
        if #available(macOS 26.0, *), let svc = entry.inProcessService?.serviceIfAvailable {
            return svc.imageIDs
        }
        return [:]
    }

    /// Resolves the imageID for a container, preferring the real digest and falling back to the
    /// synthetic "<image>@sha256:kanata" placeholder (or "" when the image itself is unknown).
    private func resolveImageID(name: String, image: String, realIDs: [String: String]) -> String {
        if let real = realIDs[name], !real.isEmpty { return real }
        return image.isEmpty ? "" : "\(image)@sha256:kanata"
    }

    private func makeFinalStatus(
        pod: PodSpec, ip: String, bootTime: Date, phase: String, exitCode: Int32,
        realImageIDs: [String: String] = [:],
        lastInitExitCode: Int32? = nil, lastInitContainerName: String? = nil
    ) -> PodRuntimeStatus {
        // Derive terminated reason from the exit code.
        // exit 137 = SIGKILL (128+9); the Linux OOM killer sends SIGKILL, so infer OOMKilled.
        let terminatedReason = exitCode == 137 ? "OOMKilled" : (exitCode == 0 ? "Completed" : "Error")
        func makeTerminated(_ container: ContainerSpec) -> ContainerRuntimeStatus {
            ContainerRuntimeStatus(
                name: container.name,
                ready: false,
                image: container.image,
                imageID: resolveImageID(name: container.name, image: container.image, realIDs: realImageIDs),
                containerID: "kanata://\(pod.uid)/\(container.name)",
                startedAt: bootTime,
                terminatedExitCode: exitCode,
                terminatedReason: terminatedReason
            )
        }
        // Per-container exit codes for init containers:
        //   - The failed init container uses lastInitExitCode (the true per-container code).
        //   - All other init containers show exit 0 / "Completed" (they either passed before
        //     the failing one or never ran — both map to "Completed" for status display).
        //   - When no per-init info is available, fall back to makeTerminated (VM exit code).
        func makeTerminatedInit(_ container: ContainerSpec) -> ContainerRuntimeStatus {
            let initCode: Int32
            let initReason: String
            if let failedName = lastInitContainerName, container.name == failedName,
                let failCode = lastInitExitCode {
                initCode = failCode
                initReason = failCode == 137 ? "OOMKilled" : (failCode == 0 ? "Completed" : "Error")
            } else if lastInitContainerName != nil {
                // Not the failed container — completed successfully (or never ran; show Completed).
                initCode = 0
                initReason = "Completed"
            } else {
                // No per-init info available; fall back to VM-level exit code.
                initCode = exitCode
                initReason = terminatedReason
            }
            return ContainerRuntimeStatus(
                name: container.name,
                ready: false,
                image: container.image,
                imageID: resolveImageID(name: container.name, image: container.image, realIDs: realImageIDs),
                containerID: "kanata://\(pod.uid)/\(container.name)",
                startedAt: bootTime,
                terminatedExitCode: initCode,
                terminatedReason: initReason
            )
        }
        return PodRuntimeStatus(
            podUID: pod.uid,
            phase: phase,
            podIP: ip,
            containerStatuses: pod.containers.map(makeTerminated),
            initContainerStatuses: pod.initContainers.map(makeTerminatedInit),
            startTime: bootTime
        )
    }

    private func makeRunningStatus(
        pod: PodSpec, ip: String, bootTime: Date,
        restartCount: Int32 = 0,
        realImageIDs: [String: String] = [:]
    ) -> PodRuntimeStatus {
        PodRuntimeStatus(
            podUID: pod.uid,
            phase: "Running",
            podIP: ip,
            containerStatuses: pod.containers.map { container in
                ContainerRuntimeStatus(
                    name: container.name,
                    ready: true,
                    restartCount: restartCount,
                    image: container.image,
                    imageID: resolveImageID(name: container.name, image: container.image, realIDs: realImageIDs),
                    containerID: "kanata://\(pod.uid)/\(container.name)",
                    startedAt: bootTime
                )
            },
            // All init containers are already terminated by the time the pod is Running.
            // H1 fix: explicitly set terminatedExitCode=0 / terminatedReason="Completed" so
            // buildContainerStatusEntry emits state.terminated with the correct exit code
            // instead of relying on the nil ?? 0 fallback.
            initContainerStatuses: pod.initContainers.map { container in
                ContainerRuntimeStatus(
                    name: container.name,
                    ready: false,
                    image: container.image,
                    imageID: resolveImageID(name: container.name, image: container.image, realIDs: realImageIDs),
                    containerID: "kanata://\(pod.uid)/\(container.name)",
                    startedAt: bootTime,
                    terminatedExitCode: 0,
                    terminatedReason: "Completed"
                )
            },
            startTime: bootTime
        )
    }

    /// Pod state during CrashLoopBackOff (backoff wait or VM re-spawn).
    /// Like K8s: phase stays Running, container is not-ready, restartCount increments,
    /// and lastState.terminated carries the previous instance's exit info.
    private func makeBackoffStatus(entry: ShimEntry) -> PodRuntimeStatus {
        let pod = entry.pod
        let realImageIDs = imageIDs(for: entry)
        func waitingStatus(_ container: ContainerSpec) -> ContainerRuntimeStatus {
            ContainerRuntimeStatus(
                name: container.name,
                ready: false,
                restartCount: Int32(entry.restartCount),
                image: container.image,
                imageID: resolveImageID(name: container.name, image: container.image, realIDs: realImageIDs),
                containerID: "kanata://\(pod.uid)/\(container.name)",
                startedAt: nil,
                lastExitCode: entry.lastExitCode,
                lastFinishedAt: entry.lastFinishedAt,
                lastStartedAt: entry.lastStartedAt
            )
        }
        return PodRuntimeStatus(
            podUID: pod.uid,
            phase: "Running",
            podIP: entry.assignedIP,
            containerStatuses: pod.containers.map(waitingStatus),
            initContainerStatuses: pod.initContainers.map { container in
                ContainerRuntimeStatus(
                    name: container.name,
                    ready: false,
                    image: container.image,
                    imageID: resolveImageID(name: container.name, image: container.image, realIDs: realImageIDs),
                    containerID: "kanata://\(pod.uid)/\(container.name)",
                    startedAt: nil
                )
            },
            startTime: entry.bootTime
        )
    }

    private func statusFromResponse(
        _ resp: ShimV1_StatusResponse,
        pod: PodSpec,
        ip: String,
        bootTime: Date,
        restartCount: Int32 = 0,
        lastExitCode: Int32? = nil,
        lastFinishedAt: Date? = nil,
        lastStartedAt: Date? = nil
    ) -> PodRuntimeStatus {
        var phase: String
        switch resp.vmState {
        case "running": phase = "Running"
        case "stopped": phase = "Succeeded"
        default: phase = "Pending"
        }

        // Partition the shim's ContainerStatuses into app containers (for filtering).
        // initNames is not used here — init statuses are built in spec order via respContainersByName.
        let appNames = Set(pod.containers.map(\.name))

        func toRuntimeStatus(_ cs: ShimV1_ContainerStatus) -> ContainerRuntimeStatus {
            let ready = cs.state == "running"
            let isTerminated = cs.state == "terminated"
            let allSpecs = pod.initContainers + pod.containers
            let image = allSpecs.first(where: { $0.name == cs.id })?.image ?? ""
            // H1 fix: propagate the shim-reported exit code for terminated containers.
            // Without this, terminated init containers always show exitCode 0 (the nil ?? 0 fallback
            // in buildContainerStatusEntry), hiding the real exit code of failed init containers.
            let terminatedExitCode: Int32? = isTerminated ? cs.exitCode : nil
            let terminatedReason: String?
            if isTerminated {
                terminatedReason =
                    cs.exitCode == 137
                    ? "OOMKilled"
                    : (cs.exitCode == 0 ? "Completed" : "Error")
            } else {
                terminatedReason = nil
            }
            return ContainerRuntimeStatus(
                name: cs.id,
                ready: ready,
                restartCount: restartCount,
                image: image,
                // Prefer the real OCI image identifier reported by the shim (captured at pull time);
                // fall back to the synthetic placeholder only when the shim did not supply a digest.
                imageID: !cs.imageID.isEmpty ? cs.imageID : (image.isEmpty ? "" : "\(image)@sha256:kanata"),
                containerID: "kanata://\(pod.uid)/\(cs.id)",
                // M8-fix: preserve startedAt for terminated containers (bootTime) so
                // state.terminated.startedAt is non-null.
                startedAt: (ready || isTerminated) ? bootTime : nil,
                lastExitCode: lastExitCode,
                lastFinishedAt: lastFinishedAt,
                lastStartedAt: lastStartedAt,
                terminatedExitCode: terminatedExitCode,
                terminatedReason: terminatedReason
            )
        }

        // Fix 4: build init statuses in spec order (pod.initContainers order) so that
        // K8s receives them in the same order as they were declared, regardless of the
        // order the shim happened to report them in resp.containers.
        let respContainersByName = Dictionary(
            resp.containers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }
        )
        let respInitStatuses = pod.initContainers.compactMap { container in
            respContainersByName[container.name].map(toRuntimeStatus)
        }
        let respAppStatuses = resp.containers.filter { appNames.contains($0.id) }.map(toRuntimeStatus)

        // Fix 5: when vmState is "running" but every app container has already terminated,
        // the VM shell is still technically alive while all workloads have exited.
        // Override phase based on restartPolicy so kubectl shows the correct terminal state.
        if phase == "Running" && !respAppStatuses.isEmpty
            && respAppStatuses.allSatisfy({ $0.terminatedExitCode != nil }) {
            let allSucceeded = respAppStatuses.allSatisfy { $0.terminatedExitCode == 0 }
            switch pod.restartPolicy {
            case .never:
                phase = allSucceeded ? "Succeeded" : "Failed"
            case .onFailure:
                if allSucceeded { phase = "Succeeded" }
            // else: keep Running — OnFailure will restart the failed container
            case .always:
                break  // keep Running — Always restarts regardless of exit code
            }
        }

        // Fallback when no information is available from the shim.
        let fallback = makeRunningStatus(pod: pod, ip: ip, bootTime: bootTime, restartCount: restartCount)

        return PodRuntimeStatus(
            podUID: pod.uid,
            phase: phase,
            podIP: ip,
            containerStatuses: respAppStatuses.isEmpty ? fallback.containerStatuses : respAppStatuses,
            initContainerStatuses: respInitStatuses.isEmpty ? fallback.initContainerStatuses : respInitStatuses,
            startTime: bootTime
        )
    }

    private func cleanup(entry: ShimEntry) {
        runningShims.removeValue(forKey: entry.uid)
        releaseIP(entry.assignedIP)
        // In-process: stop the Exec loopback server and discard the in-memory exit code.
        entry.serverTask?.cancel()
        inProcessExitCodes.removeValue(forKey: entry.uid)
        try? FileManager.default.removeItem(atPath: entry.socketPath)
        try? FileManager.default.removeItem(atPath: "\(entry.socketPath).exit")
        try? FileManager.default.removeItem(atPath: entry.pidFilePath)
        try? FileManager.default.removeItem(atPath: "\(runDir)/\(entry.uid).meta")

        // Delete rootfs .img files.
        // Paths match the naming convention in KanataPodShim.swift:
        //   shim-initfs-{safeUID}.img
        //   shim-rootfs-{safeUID}-{containerName}.img
        // Not called from performRestart (the shim itself does removeItem → recreate, which would conflict).
        let safeUID = entry.uid.replacingOccurrences(of: "/", with: "_")
        let rootfsDir = "\(artifactsDir)/rootfs"
        let initfsPath = "\(rootfsDir)/shim-initfs-\(safeUID).img"
        if FileManager.default.fileExists(atPath: initfsPath) {
            do {
                try FileManager.default.removeItem(atPath: initfsPath)
                logger.info("PodRuntime: removed initfs", metadata: ["path": .string(initfsPath)])
            } catch {
                logger.warning(
                    "PodRuntime: failed to remove initfs",
                    metadata: ["path": .string(initfsPath), "error": .string("\(error)")])
            }
        }
        let allContainers = entry.pod.initContainers + entry.pod.containers
        for container in allContainers {
            let rootfsPath = "\(rootfsDir)/shim-rootfs-\(safeUID)-\(container.name).img"
            if FileManager.default.fileExists(atPath: rootfsPath) {
                do {
                    try FileManager.default.removeItem(atPath: rootfsPath)
                    logger.info(
                        "PodRuntime: removed rootfs",
                        metadata: ["container": .string(container.name), "path": .string(rootfsPath)])
                } catch {
                    logger.warning(
                        "PodRuntime: failed to remove rootfs",
                        metadata: [
                            "container": .string(container.name),
                            "path": .string(rootfsPath), "error": .string("\(error)")
                        ])
                }
            }
        }
        // e2e-m8 T5 marker: grep "PodRuntime: cleanup rootfs" to verify rootfs GC completion.
        logger.info(
            "PodRuntime: cleanup rootfs",
            metadata: ["uid": .string(entry.uid), "safe_uid": .string(safeUID)])
    }

    /// Sweeps orphaned blobs from ImageStore (best-effort).
    private func performBlobGC() async {
        let imagesDir = "\(artifactsDir)/images"
        do {
            let store = try ImageStore(path: URL(fileURLWithPath: imagesDir))
            let (deleted, freed) = try await store.cleanUpOrphanedBlobs()
            if !deleted.isEmpty || freed > 0 {
                logger.info(
                    "PodRuntime: blob GC completed",
                    metadata: [
                        "deleted_count": .string("\(deleted.count)"),
                        "freed_bytes": .string("\(freed)")
                    ])
            }
        } catch {
            logger.warning("PodRuntime: blob GC failed (non-fatal)", metadata: ["error": "\(error)"])
        }
    }

    // MARK: - Statistics helper

    /// Retrieves Statistics from the in-process service.
    private func statisticsFor(entry: ShimEntry) async -> ShimV1_StatisticsResponse? {
        if #available(macOS 26.0, *), let svc = entry.inProcessService?.serviceIfAvailable {
            return try? await svc.statisticsCore()
        }
        return nil
    }

    // MARK: - ContainerRestarter

    /// Called on liveness probe failure etc. ADR-0006 Case A: restarts the pod together with its VM.
    /// L2-fix: record lastExitCode/lastFinishedAt/lastStartedAt before triggering restart so that
    /// lastState.terminated is populated after a liveness-triggered restart. Exit code 137 matches
    /// kubelet behavior (SIGKILL for liveness failure).
    public func restartContainer(podUID: String, containerName: String) async {
        logger.info(
            "PodRuntime: restartContainer called",
            metadata: ["uid": .string(podUID), "container": .string(containerName)])
        if var entry = runningShims[podUID] {
            entry.lastExitCode = 137  // SIGKILL — kubelet convention for liveness kill
            entry.lastFinishedAt = Date()
            entry.lastStartedAt = entry.bootTime
            runningShims[podUID] = entry
        }
        await triggerRestart(uid: podUID)
    }

    // MARK: - Private: restart

    /// Restarts a pod together with its VM. Includes backoff and double-restart checks.
    private func triggerRestart(uid: String) async {
        // Prevent double-start if the pod is already starting or restarting.
        guard !startingPods.contains(uid), !restartingPods.contains(uid) else {
            logger.debug(
                "PodRuntime: restart skipped (already starting/restarting)",
                metadata: ["uid": .string(uid)])
            return
        }

        guard var entry = runningShims[uid] else {
            logger.warning(
                "PodRuntime: restart requested but no runningShims entry",
                metadata: ["uid": .string(uid)])
            return
        }

        // Check restartPolicy.
        let policy = entry.pod.restartPolicy
        guard policy != .never else {
            logger.info(
                "PodRuntime: restart skipped (restartPolicy: Never)",
                metadata: ["uid": .string(uid)])
            return
        }

        // Check OnFailure when the exit code is known.
        // Fall back to lastInitExitCode when the app-level exit code is not yet recorded
        // (e.g. an init container failed — inProcessExitCodes may not have been set yet).
        if policy == .onFailure {
            let exitCode = inProcessExitCodes[uid] ?? entry.lastInitExitCode ?? 0
            guard exitCode != 0 else {
                logger.info(
                    "PodRuntime: restart skipped (restartPolicy: OnFailure, exit 0)",
                    metadata: ["uid": .string(uid)])
                return
            }
        }

        // CrashLoopBackOff: wait backoffSeconds before each restart.
        // The wait doubles on each restart: 10s → 20s → 40s → … capped at 300s.
        // restartCount is incremented by 1 on each crash.
        // (Previously, performRestart did not carry backoffDeadline forward, resetting it to nil
        //  each time and causing immediate restarts — making backoff entirely ineffective.)
        restartingPods.insert(uid)

        let waitSeconds = entry.backoffSeconds
        entry.restartCount += 1
        entry.backoffSeconds = min(entry.backoffSeconds * 2, 300.0)
        // backoffDeadline records the scheduled restart time for status display.
        entry.backoffDeadline = Date().addingTimeInterval(waitSeconds)
        runningShims[uid] = entry

        logger.info(
            "PodRuntime: scheduling restart (CrashLoopBackOff)",
            metadata: [
                "uid": .string(uid),
                "restart_count": .stringConvertible(entry.restartCount),
                "wait_seconds": .stringConvertible(Int(waitSeconds)),
                "next_backoff_seconds": .stringConvertible(entry.backoffSeconds)
            ])

        Task { [weak self] in
            if waitSeconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(waitSeconds * 1_000_000_000))
            }
            guard let self else { return }
            await self.performRestart(uid: uid)
        }
    }

    /// Immediately inserts uid into restartingPods and calls performRestart without any backoff delay.
    /// Used from performRestartInProcess when an init container fails — the backoff state has
    /// already been committed to the ShimEntry by restoreRetryEntry, so we skip the sleep.
    private func directRestart(uid: String) async {
        restartingPods.insert(uid)
        await performRestart(uid: uid)
    }

    /// Actually stops and restarts the VM. Runs on the actor context.
    private func performRestart(uid: String) async {
        defer { restartingPods.remove(uid) }

        guard let entry = runningShims[uid] else {
            logger.warning(
                "PodRuntime: performRestart: entry not found",
                metadata: ["uid": .string(uid)])
            return
        }

        logger.info(
            "PodRuntime: performing VM restart",
            metadata: [
                "uid": .string(uid),
                "restart_count": .stringConvertible(entry.restartCount),
                "mode": .string("in-process")
            ])

        // After a crash, rebuild the VM together with its in-process service.
        await performRestartInProcess(uid: uid, entry: entry)
    }

    /// Recreates and restarts an in-process pod. The VM is re-created together with its in-process service.
    private func performRestartInProcess(uid: String, entry: ShimEntry) async {
        let restartCount = entry.restartCount
        let pod = entry.pod
        let ip = entry.assignedIP
        let socketPath = entry.socketPath
        let pidFilePath = entry.pidFilePath

        // Stop the old service (treated as an explicit stop to suppress onPodExited).
        stoppingPods.insert(uid)
        if #available(macOS 26.0, *), let svc = entry.inProcessService?.serviceIfAvailable, !svc.isStopped {
            await svc.requestStop(gracePeriodSeconds: 0)
        }
        entry.serverTask?.cancel()
        stoppingPods.remove(uid)

        // Rotate container log files before re-booting so that logs --previous can read the prior run.
        // All container file handles are closed after requestStop completes (CRILogFile.closeStream
        // closes the FileHandle when both streams are closed, which happens on container exit).
        // Rotate: container.log → container.log.1  (keeping one prior generation, matching CRILogFile.rotate).
        rotateContainerLogs(uid: uid, pod: pod)

        // Clean up old socket/exit files and discard the in-memory exit code.
        try? FileManager.default.removeItem(atPath: socketPath)
        try? FileManager.default.removeItem(atPath: "\(socketPath).exit")
        inProcessExitCodes.removeValue(forKey: uid)
        // Mark as starting before removing from runningShims so that getPodStatus
        // returns "Pending" during the gap between removeValue and the new entry insertion.
        // Without this, getPodStatus returns nil and PodController may attempt a double-start.
        startingPods.insert(uid)
        runningShims.removeValue(forKey: uid)

        func restoreRetryEntry(reason: String) {
            logger.error(
                "PodRuntime: in-process restart failed — will retry after backoff",
                metadata: ["uid": .string(uid), "reason": .string(reason)])
            let retryEntry = ShimEntry(
                uid: uid, socketPath: socketPath, pidFilePath: pidFilePath,
                assignedIP: ip, bootTime: entry.bootTime, pod: pod,
                restartCount: restartCount, backoffSeconds: entry.backoffSeconds,
                backoffDeadline: Date().addingTimeInterval(entry.backoffSeconds),
                lastExitCode: entry.lastExitCode, lastFinishedAt: entry.lastFinishedAt,
                lastStartedAt: entry.lastStartedAt,
                nodeContext: entry.nodeContext
            )
            runningShims[uid] = retryEntry
        }

        guard #available(macOS 26.0, *) else {
            startingPods.remove(uid)
            restoreRetryEntry(reason: "macOS 26+ required")
            for cb in exitCallbacks { await cb(uid) }
            return
        }

        // Carry over nodeContext. The node context (gateway IP/UID) does not change on restart.
        let nodeContext = entry.nodeContext
        let isGatewayPod = gatewayUIDs.contains(uid)

        let service: PodHost.PodShimService
        let serverTask: Task<Void, Never>
        let bootTime: Date
        do {
            (service, serverTask, bootTime) = try await bootInProcess(
                uid: uid, pod: pod, assignedIP: ip, socketPath: socketPath,
                nodeContext: nodeContext, isGatewayPod: isGatewayPod
            )
        } catch let initErr as PodHost.InitContainerFailedError {
            // Fix 9: init container failure during a restart — record the per-container exit code,
            // restore the retry entry (preserving backoff state), then schedule another boot attempt
            // directly (without triggering a new backoff sleep — the deadline is already set).
            startingPods.remove(uid)
            inProcessExitCodes[uid] = initErr.exitCode
            restoreRetryEntry(reason: "init container failed: \(initErr.containerName)")
            // Annotate the retry entry with init container info so status reports the right exit code.
            if var retryEntry = runningShims[uid] {
                retryEntry.lastInitExitCode = initErr.exitCode
                retryEntry.lastInitContainerName = initErr.containerName
                runningShims[uid] = retryEntry
            }
            for cb in exitCallbacks { await cb(uid) }
            Task { [weak self] in
                guard let self else { return }
                await self.directRestart(uid: uid)
            }
            return
        } catch {
            startingPods.remove(uid)
            restoreRetryEntry(reason: "boot: \(error)")
            for cb in exitCallbacks { await cb(uid) }
            return
        }

        persistMeta(
            uid: uid, ip: ip, socketPath: socketPath, pidFilePath: pidFilePath, pod: pod,
            restartCount: restartCount, backoffSeconds: entry.backoffSeconds,
            lastExitCode: entry.lastExitCode, lastFinishedAt: entry.lastFinishedAt,
            lastStartedAt: entry.lastStartedAt)

        let newEntry = ShimEntry(
            uid: uid,
            socketPath: socketPath,
            pidFilePath: pidFilePath,
            assignedIP: ip,
            bootTime: bootTime,
            pod: pod,
            inProcessService: InProcessServiceBox(service),
            serverTask: serverTask,
            restartCount: restartCount,
            backoffSeconds: entry.backoffSeconds,
            backoffDeadline: entry.backoffDeadline,
            lastExitCode: entry.lastExitCode,
            lastFinishedAt: entry.lastFinishedAt,
            lastStartedAt: entry.lastStartedAt,
            // Fix 2: clear init-container-specific exit info on successful restart so that
            // subsequent terminal status reports use the VM-level exit code, not the stale init code.
            lastInitExitCode: nil,
            lastInitContainerName: nil,
            nodeContext: nodeContext
        )
        runningShims[uid] = newEntry
        startingPods.remove(uid)

        logger.info(
            "PodRuntime: in-process VM restarted successfully",
            metadata: [
                "uid": .string(uid),
                "restart_count": .stringConvertible(restartCount),
                "ip": .string(ip)
            ])
        restartingPods.remove(uid)
        for cb in exitCallbacks { await cb(uid) }
    }
}

// MARK: - PodRuntimeImpl log rotation helpers

extension PodRuntimeImpl {
    /// Rotates existing container log files and recreates empty placeholders so that
    /// `kubectl logs` returns 200 (empty) instead of 404 during the restart gap.
    fileprivate func rotateContainerLogs(uid: String, pod: PodSpec) {
        let logBase = "\(runDir)/pods/\(uid)/logs"
        let fm = FileManager.default
        if let logFiles = try? fm.contentsOfDirectory(atPath: logBase) {
            for filename in logFiles where filename.hasSuffix(".log") && !filename.hasSuffix(".log.1") {
                let current = "\(logBase)/\(filename)"
                let rotated = "\(current).1"
                try? fm.removeItem(atPath: rotated)
                try? fm.moveItem(atPath: current, toPath: rotated)
            }
        }
        // Re-create empty log files for each container after rotation.
        for container in pod.containers {
            let emptyLog = "\(logBase)/\(container.name).log"
            if !fm.fileExists(atPath: emptyLog) { fm.createFile(atPath: emptyLog, contents: nil) }
        }
        for container in pod.initContainers {
            let emptyLog = "\(logBase)/\(container.name).log"
            if !fm.fileExists(atPath: emptyLog) { fm.createFile(atPath: emptyLog, contents: nil) }
        }
    }
}

// MARK: - ShimEntry

struct ShimEntry: Sendable {
    let uid: String
    let socketPath: String
    let pidFilePath: String
    let assignedIP: String
    let bootTime: Date
    let pod: PodSpec
    /// VM supervisor reference in in-process mode (M23 Stage B).
    /// PodShimService is @unchecked Sendable; boxed to cross the Sendable boundary.
    let inProcessService: InProcessServiceBox?
    /// Task driving the Exec loopback gRPC server in in-process mode.
    /// Cancelled by stopPod / cleanup.
    let serverTask: Task<Void, Never>?
    /// Restart count. Used for CrashLoopBackOff display and backoff calculation.
    var restartCount: Int
    /// Current backoff wait in seconds. 10s→20s→40s→…→300s cap. Maintained even after a successful restart.
    var backoffSeconds: Double
    /// Time at which the next restart is permitted. Non-nil while backoff is in progress.
    var backoffDeadline: Date?
    /// Exit code of the previous instance. Maps to K8s lastState.terminated.exitCode. Non-nil only after a restart.
    var lastExitCode: Int32?
    /// Termination time of the previous instance. Maps to K8s lastState.terminated.finishedAt.
    var lastFinishedAt: Date?
    /// Start time of the previous instance. Maps to K8s lastState.terminated.startedAt.
    var lastStartedAt: Date?
    /// Exit code of the init container that failed most recently. Used so makeFinalStatus can report
    /// per-container exit codes for init containers instead of the VM-level exit code.
    var lastInitExitCode: Int32?
    /// Name of the init container that failed most recently. Paired with lastInitExitCode.
    var lastInitContainerName: String?
    /// Gateway context for the node this entry belongs to.
    /// Holds the NodeNetworkContext passed to startPod as-is.
    /// Carried over to bootInProcess on restart.
    var nodeContext: NodeNetworkContext

    init(
        uid: String,
        socketPath: String,
        pidFilePath: String,
        assignedIP: String,
        bootTime: Date,
        pod: PodSpec,
        inProcessService: InProcessServiceBox? = nil,
        serverTask: Task<Void, Never>? = nil,
        restartCount: Int = 0,
        backoffSeconds: Double = 10.0,
        backoffDeadline: Date? = nil,
        lastExitCode: Int32? = nil,
        lastFinishedAt: Date? = nil,
        lastStartedAt: Date? = nil,
        lastInitExitCode: Int32? = nil,
        lastInitContainerName: String? = nil,
        nodeContext: NodeNetworkContext = NodeNetworkContext(gatewayIP: "", gatewayUID: "")
    ) {
        self.uid = uid
        self.socketPath = socketPath
        self.pidFilePath = pidFilePath
        self.assignedIP = assignedIP
        self.bootTime = bootTime
        self.pod = pod
        self.inProcessService = inProcessService
        self.serverTask = serverTask
        self.restartCount = restartCount
        self.backoffSeconds = backoffSeconds
        self.backoffDeadline = backoffDeadline
        self.lastExitCode = lastExitCode
        self.lastFinishedAt = lastFinishedAt
        self.lastStartedAt = lastStartedAt
        self.lastInitExitCode = lastInitExitCode
        self.lastInitContainerName = lastInitContainerName
        self.nodeContext = nodeContext
    }

    /// Returns whether the in-process service is alive. Treated as alive unless the service is stopped.
    var isAlive: Bool {
        if let box = inProcessService {
            if #available(macOS 26.0, *), let podSvc = box.serviceIfAvailable {
                return !podSvc.isStopped
            }
            return true
        }
        // inProcessService == nil means this is a restart entry waiting in backoff (dead).
        return false
    }
}

// MARK: - InProcessServiceBox

/// Box for storing PodHost.PodShimService in ShimEntry across a Sendable boundary.
/// PodShimService is @unchecked Sendable and @available(macOS 26.0, *), so it is stored
/// as AnyObject to allow unconditional storage and cast back under an availability guard.
final class InProcessServiceBox: @unchecked Sendable {
    private let object: AnyObject
    init(_ object: AnyObject) { self.object = object }

    @available(macOS 26.0, *)
    var service: PodHost.PodShimService {
        guard let svc = object as? PodHost.PodShimService else {
            fatalError("InProcessServiceBox holds unexpected type: \(type(of: object))")
        }
        return svc
    }

    @available(macOS 26.0, *)
    var serviceIfAvailable: PodHost.PodShimService? { object as? PodHost.PodShimService }
}

// MARK: - MetricsProvider

extension PodRuntimeImpl: MetricsProvider {
    /// Issues Statistics RPCs to all shims concurrently and aggregates node + container metrics.
    /// Excludes gateway UIDs and stopped shims.
    /// When `forNode` is non-empty, only pods whose `nodeContext.nodeName` matches are included,
    /// preventing duplicate pod points across multi-node clusters that share one PodRuntimeImpl.
    public func collectMetrics(forNode: String) async -> NodeMetricsSnapshot {
        let entries = runningShims.values.filter { entry in
            !gatewayUIDs.contains(entry.uid) && entry.isAlive
                && (forNode.isEmpty || entry.nodeContext.nodeName == forNode)
        }
        let timestamp = Date()

        var allContainers: [PodContainerMetrics] = []
        var nodeCPUUsec: UInt64 = 0
        var nodeMemWSBytes: UInt64 = 0

        await withTaskGroup(of: (ShimEntry, ShimV1_StatisticsResponse?).self) { group in
            for entry in entries {
                group.addTask {
                    let resp = await self.statisticsFor(entry: entry)
                    return (entry, resp)
                }
            }
            for await (entry, resp) in group {
                guard let resp else { continue }
                let startTime = entry.bootTime
                for cstat in resp.containers {
                    let cpuSec = Double(cstat.cpuUsageUsec) / 1_000_000.0
                    allContainers.append(
                        PodContainerMetrics(
                            namespace: entry.pod.namespace,
                            podName: entry.pod.name,
                            podUID: entry.pod.uid,
                            containerName: cstat.id,
                            cpuUsageSeconds: cpuSec,
                            memoryWorkingSetBytes: cstat.memoryWorkingSetBytes,
                            startTime: startTime
                        ))
                    nodeCPUUsec += cstat.cpuUsageUsec
                    nodeMemWSBytes += cstat.memoryWorkingSetBytes
                }
            }
        }

        return NodeMetricsSnapshot(
            nodeCPUUsageSeconds: Double(nodeCPUUsec) / 1_000_000.0,
            nodeMemoryWorkingSetBytes: nodeMemWSBytes,
            timestamp: timestamp,
            containers: allContainers
        )
    }
}

// MARK: - Comparable extension for clamped

extension Comparable {
    fileprivate func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
