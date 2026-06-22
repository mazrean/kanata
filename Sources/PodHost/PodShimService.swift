// PodHost — core per-pod VM supervisor library (M23 Stage A)
//
// Origin: extracted PodShimService and supporting types from kanata-pod-shim/KanataPodShim.swift.
// The kanata-pod-shim executable is reduced to a thin main that wraps this library in a gRPC server.
// In Stage B, PodRuntime imports this library directly, replacing shim spawn.
//
// CreatePod flow:
//   1. Obtain the vmnet network (VmnetSource):
//      - .injected(ref:subnet:gateway:ipv6Gateway:): use the caller-owned vmnet_network_ref directly
//        (ADR-0022: 1 reservation per cluster; do not CFRelease per-pod)
//   2. NATNetworkInterface(reference:) → LinuxPod boot
//   3. Serve Status / StopPod / Statistics / Exec RPCs

import Containerization
import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import Darwin
import Foundation
import GRPCCore
import KanataCore
import KanataShimAPI
import Logging
import VmnetSupport
import XPC
import struct ContainerizationOS.Terminal
import vmnet

// MARK: - VmnetSource

/// Injection-style selector for how to obtain the vmnet network during CreatePod (M23 Stage A).
///
/// - `.injected`: receives the `vmnet_network_ref` owned by the caller (run-node/PodRuntime)
///   and creates `VmnetNetwork.Interface(reference:)` directly from that ref.
///   Ownership of the ref stays with the caller; CFRelease is not called per-pod. The host releases it in bulk.
@available(macOS 26.0, *)
public enum VmnetSource: Sendable {
    /// Passes the caller-owned vmnet_network_ref and a resolved subnet/gateway.
    /// subnet is in "x.x.x.0" form. gateway is set as the pod's VmnetNetwork.Interface.ipv4Gateway:
    ///   - Regular pod: the node's gateway VM IP (.5/.6/.7 etc., ADR-0023 D-5).
    ///   - Gateway VM itself: host bridge IP (.1, to avoid routing loops).
    ///   - Empty string: falls back to subnetBase.1 (backward compatibility / tests).
    /// ipv6Gateway is the IPv6 next-hop for the Pod's default route. Nil means IPv4-only (prefix unavailable).
    ///   - Regular pod: the node's gateway VM IPv6 (e.g. "fd00:0:0:d2::5").
    ///   - Gateway VM itself / CP static pod (useHostGateway): owner.actualIPv6Gateway (e.g. "fd00:0:0:d2::1").
    ///   - Nil: vmnet IPv6 prefix not available — ipv6Address/ipv6Gateway are omitted from the iface.
    case injected(ref: VmnetRefBox, subnet: String, gateway: String, ipv6Gateway: String?)
}

// MARK: - PodShimService

@available(macOS 26.0, *)
public final class PodShimService: PodShim.SimpleServiceProtocol, @unchecked Sendable {
    private let podUID: String
    private let logger: Logger
    private let lock = NSLock()
    /// File where the representative container exit code is written just before the shim exits.
    /// The shim process always exits with code 0, so PodRuntime reads this file for
    /// lastState.terminated.exitCode and restartPolicy evaluation.
    private let exitFilePath: String
    /// vmnet source passed from the in-process API. The VM is started from this ref during CreatePod.
    private let injectedVmnetSource: VmnetSource

    /// In-process mode (M23 Stage B): PodRuntime holds this service directly in the process.
    /// When true, requestStop does not call `exit(0)`; instead it notifies stop/exit via callback.
    /// In the shim process path (false), `exit(0)` is called as before.
    private let inProcess: Bool

    /// Called in in-process mode when all app containers have exited and the VM has stopped.
    /// PodRuntime uses this to evaluate restartPolicy, trigger restarts, and transition to Succeeded/Failed.
    /// Passes the representative exit code. Called outside the lock.
    private let onPodExited: (@Sendable (Int32) -> Void)?

    // In-VM absolute path for the kanata-probe binary injected into all Pod VMs via virtiofs.
    // Must match ProbeRunner.kanataProbePath.
    private static let kanataProbePath = "/run/kanata/bin/kanata-probe"

    // VM lifecycle state (protected by lock)
    private var vmState: VMState = .idle
    private var vmPod: LinuxPod?
    private var bootTime: Int64 = 0
    private var assignedIP: String = ""
    // containerStatuses: id → (state, exitCode, reason)
    private var containerStatuses: [String: ContainerStatusEntry] = [:]
    // Keep-alive reference for vmnet_network_ref (ownership remains with the calling host).
    private var vmnetRef: VmnetRefBox?
    // Continuation waiting for createPod to complete.
    private var createPodContinuation: CheckedContinuation<ShimV1_CreatePodResponse, Error>?

    private struct ContainerStatusEntry {
        var state: String
        var exitCode: Int32
        var reason: String
    }

    private enum VMState: String {
        case idle = "idle"
        case starting = "starting"
        case running = "running"
        case stopping = "stopping"
        case stopped = "stopped"
    }

    /// - Parameters:
    ///   - injectedVmnetSource: Caller-owned vmnet source. CreatePod starts the VM from this ref
    ///     without making any netd connections (Stage B in-process path).
    public init(podUID: String, socketPath: String, logger: Logger,
                injectedVmnetSource: VmnetSource,
                inProcess: Bool = false,
                onPodExited: (@Sendable (Int32) -> Void)? = nil) {
        self.podUID = podUID
        self.exitFilePath = "\(socketPath).exit"
        self.logger = logger
        self.injectedVmnetSource = injectedVmnetSource
        self.inProcess = inProcess
        self.onPodExited = onPodExited
    }

    /// Returns the current vmState (used by PodRuntime on the in-process path to determine liveness).
    public var isStopped: Bool {
        lock.withLock { vmState == .stopped }
    }

    // MARK: - CreatePod

    public func createPod(
        request: ShimV1_CreatePodRequest,
        context: GRPCCore.ServerContext
    ) async throws -> ShimV1_CreatePodResponse {
        try await createPodCore(request: request)
    }

    /// Core implementation of CreatePod. Shared between the in-process path (direct call from PodRuntime) and the gRPC path.
    public func createPodCore(
        request: ShimV1_CreatePodRequest
    ) async throws -> ShimV1_CreatePodResponse {
        logger.info("CreatePod RPC", metadata: [
            "pod_uid": .string(request.podUID),
            "assigned_ip": .string(request.assignedIP),
            "kernel": .string(request.kernelPath),
            "init_containers": "\(request.initContainers.count)",
            "containers": "\(request.containers.count)",
            "volumes": "\(request.volumes.count)",
        ])

        let allContainerIDs = request.initContainers.map(\.id) + request.containers.map(\.id)
        lock.withLock {
            vmState = .starting
            assignedIP = request.assignedIP
            containerStatuses = Dictionary(uniqueKeysWithValues: allContainerIDs.map {
                ($0, ContainerStatusEntry(state: "waiting", exitCode: 0, reason: ""))
            })
        }

        do {
            let resp = try await bootVM(request: request)
            return resp
        } catch {
            lock.withLock {
                vmState = .stopped
                for key in containerStatuses.keys {
                    containerStatuses[key] = ContainerStatusEntry(
                        state: "terminated",
                        exitCode: -1,
                        reason: "\(error)"
                    )
                }
            }
            logger.error("CreatePod failed", metadata: ["error": "\(error)"])
            throw error
        }
    }

    // MARK: - Status

    public func status(
        request: ShimV1_StatusRequest,
        context: GRPCCore.ServerContext
    ) async throws -> ShimV1_StatusResponse {
        statusCore()
    }

    /// Core implementation of Status. Shared between the in-process path and the gRPC path.
    public func statusCore() -> ShimV1_StatusResponse {
        let (state, bt, ip, statuses) = lock.withLock {
            (vmState.rawValue, bootTime, assignedIP, containerStatuses)
        }

        var resp = ShimV1_StatusResponse()
        resp.podUID = podUID
        resp.vmState = state
        resp.bootTime = bt
        resp.assignedIP = ip
        resp.containers = statuses.map { (cid, entry) in
            var cs = ShimV1_ContainerStatus()
            cs.id = cid
            cs.state = entry.state
            cs.exitCode = entry.exitCode
            cs.reason = entry.reason
            return cs
        }
        return resp
    }

    // MARK: - Statistics

    public func statistics(
        request: ShimV1_StatisticsRequest,
        context: GRPCCore.ServerContext
    ) async throws -> ShimV1_StatisticsResponse {
        try await statisticsCore()
    }

    /// Core implementation of Statistics. Shared between the in-process path and the gRPC path.
    public func statisticsCore() async throws -> ShimV1_StatisticsResponse {
        let (pod, bt) = lock.withLock { (vmPod, bootTime) }

        var resp = ShimV1_StatisticsResponse()
        resp.bootTime = bt

        guard let pod else {
            // After VM stop — return empty container array (metrics-server tolerates missing data).
            return resp
        }

        let stats = (try? await pod.statistics(categories: [.cpu, .memory])) ?? []
        for containerStat in stats {
            var cs = ShimV1_ContainerStats()
            cs.id = containerStat.id
            if let cpu = containerStat.cpu {
                cs.cpuUsageUsec = cpu.usageUsec
            }
            if let mem = containerStat.memory {
                cs.memoryUsageBytes = mem.usageBytes
                cs.memoryLimitBytes = mem.limitBytes
                // working_set = usageBytes - inactiveFile (clamped to 0, per cAdvisor convention)
                let workingSet = mem.usageBytes > mem.inactiveFile
                    ? mem.usageBytes - mem.inactiveFile
                    : 0
                cs.memoryWorkingSetBytes = workingSet
            }
            resp.containers.append(cs)
        }

        return resp
    }

    // MARK: - StopPod

    public func stopPod(
        request: ShimV1_StopPodRequest,
        context: GRPCCore.ServerContext
    ) async throws -> ShimV1_StopPodResponse {
        logger.info("StopPod RPC", metadata: ["grace": "\(request.gracePeriodSeconds)"])
        await requestStop(gracePeriodSeconds: request.gracePeriodSeconds)
        return ShimV1_StopPodResponse()
    }

    // Exec RPC: bidi streaming. The first message must be setup; subsequent messages are stdin_chunk/resize/stdin_close.
    public func exec(
        request: GRPCCore.StreamingServerRequest<ShimV1_ExecClientMessage>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.StreamingServerResponse<ShimV1_ExecServerMessage> {
        // --- Pre-read the setup message ---
        var msgIter = request.messages.makeAsyncIterator()
        guard let firstMsg = try await msgIter.next(),
              case .setup(let setup) = firstMsg.payload
        else {
            throw GRPCCore.RPCError(code: .invalidArgument, message: "first message must be ExecSetup")
        }

        let pod = lock.withLock { vmPod }
        guard let pod else {
            throw GRPCCore.RPCError(code: .failedPrecondition, message: "VM not running")
        }

        logger.info("Exec RPC", metadata: [
            "container": .string(setup.containerID),
            "process_id": .string(setup.processID),
            "command": "\(setup.command)",
            "tty": "\(setup.tty)",
        ])

        // --- Bridge connecting stdout/stderr to the gRPC stream ---
        // Containerization's Writer is synchronous while RPCWriter is async, so AsyncStream acts as an intermediary.
        let outputBridge = ExecOutputBridge()

        // --- stdin bridge: wrap AsyncStream with a ReaderStream adapter ---
        let (stdinStream, stdinCont) = AsyncStream<Data>.makeStream()
        let stdinReader = GRPCStdinReader(stream: stdinStream)

        // msgIter is non-Sendable, but only Task B accesses it here, so this is safe.
        // Wrapped with nonisolated(unsafe) to bypass the Sendable boundary check.
        nonisolated(unsafe) var unsafeIter = msgIter

        return GRPCCore.StreamingServerResponse(of: ShimV1_ExecServerMessage.self) { [weak self] writer in
            guard let self else {
                return [:]
            }

            // --- CreateProcess: send the process spec to vminitd via execInContainer ---
            let processID = setup.processID.isEmpty ? UUID().uuidString : setup.processID
            self.logger.debug("exec: creating process in vminitd", metadata: [
                "container": .string(setup.containerID),
                "process_id": .string(processID),
                "command": "\(setup.command.isEmpty ? ["sh"] : setup.command)",
                "tty": "\(setup.tty)",
                "tty_rows": "\(setup.ttyRows)",
                "tty_cols": "\(setup.ttyCols)",
                "working_dir": .string(setup.workingDir.isEmpty ? "(default)" : setup.workingDir),
                "env_count": "\(setup.env.count)",
            ])
            let process = try await pod.execInContainer(
                setup.containerID,
                processID: processID
            ) { config in
                config.arguments = setup.command.isEmpty ? ["sh"] : setup.command
                if !setup.env.isEmpty { config.environmentVariables = setup.env }
                if !setup.workingDir.isEmpty { config.workingDirectory = setup.workingDir }
                config.stdin = stdinReader
                if setup.tty {
                    config.terminal = true
                    config.stdout = outputBridge.makeWriter(isStdout: true)
                    // TTY: stderr is merged into stdout, so leave it nil.
                } else {
                    config.terminal = false
                    config.stdout = outputBridge.makeWriter(isStdout: true)
                    config.stderr = outputBridge.makeWriter(isStdout: false)
                }
            }
            self.logger.info("exec: process created (vminitd CreateProcess OK)", metadata: [
                "container": .string(setup.containerID),
                "process_id": .string(processID),
                "tty": "\(setup.tty)",
            ])

            // --- StartProcess ---
            try await process.start()
            self.logger.info("exec: process started (vminitd StartProcess OK)", metadata: [
                "container": .string(setup.containerID),
                "process_id": .string(processID),
            ])

            // --- Initial resize (TTY only) ---
            if setup.tty && (setup.ttyRows > 0 || setup.ttyCols > 0) {
                let cols = UInt16(clamping: setup.ttyCols)
                let rows = UInt16(clamping: setup.ttyRows)
                self.logger.debug("exec: initial resize (ResizeProcess)", metadata: [
                    "container": .string(setup.containerID),
                    "process_id": .string(processID),
                    "cols": "\(cols)",
                    "rows": "\(rows)",
                ])
                try? await process.resize(to: Terminal.Size(width: cols, height: rows))
            }

            // --- Concurrent tasks ---
            try await withThrowingTaskGroup(of: Void.self) { group in
                // Task A: consume the outputBridge stream and write to the gRPC writer
                group.addTask {
                    for await chunk in outputBridge.stream {
                        var msg = ShimV1_ExecServerMessage()
                        switch chunk {
                        case .stdout(let data): msg.stdoutChunk = data
                        case .stderr(let data): msg.stderrChunk = data
                        }
                        try await writer.write(msg)
                    }
                }

                // Task B: process stdin_chunk / resize / stdin_close from the client
                // unsafeIter is wrapped with nonisolated(unsafe); only this Task accesses it.
                group.addTask {
                    defer { stdinCont.finish() }
                    while let msg = try await unsafeIter.next() {
                        switch msg.payload {
                        case .stdinChunk(let data):
                            stdinCont.yield(data)
                        case .resize(let ev):
                            let cols = UInt16(clamping: ev.cols)
                            let rows = UInt16(clamping: ev.rows)
                            guard cols > 0 && rows > 0 else {
                                self.logger.debug("exec: resize event skipped (cols=0 or rows=0)", metadata: [
                                    "container": .string(setup.containerID),
                                    "process_id": .string(processID),
                                    "cols": "\(cols)", "rows": "\(rows)",
                                ])
                                break
                            }
                            self.logger.debug("exec: resize event (ResizeProcess)", metadata: [
                                "container": .string(setup.containerID),
                                "process_id": .string(processID),
                                "cols": "\(cols)",
                                "rows": "\(rows)",
                            ])
                            try? await process.resize(to: Terminal.Size(width: cols, height: rows))
                        case .stdinClose:
                            return
                        case .setup, .none:
                            break
                        }
                    }
                }

                // Task C: wait for process exit → close the bridge → send exit_code (WaitProcess)
                group.addTask {
                    let status = try await process.wait()
                    // wait() also calls waitIoComplete() internally. Close the bridge after I/O completes.
                    outputBridge.finish()
                    self.logger.info("exec: process exited (vminitd WaitProcess OK)", metadata: [
                        "container": .string(setup.containerID),
                        "process_id": .string(processID),
                        "exit_code": "\(status.exitCode)",
                    ])
                    var msg = ShimV1_ExecServerMessage()
                    msg.exitCode = status.exitCode
                    try await writer.write(msg)
                }

                // Wait for both Task A (output drain) and Task C (process wait + exit_code) to finish.
                // Task B (stdin relay) stops when Task C is cancelled.
                try await group.waitForAll()
            }

            try? await process.closeStdin()
            try? await process.delete()
            return [:]
        }
    }

    // MARK: - Internal

    public func requestStop(gracePeriodSeconds: UInt32) async {
        let (pod, runningIDs) = lock.withLock { () -> (LinuxPod?, [String]) in
            guard vmState == .running || vmState == .starting else { return (nil, []) }
            vmState = .stopping
            let ids = containerStatuses.compactMap { id, entry in
                entry.state == "running" ? id : nil
            }
            return (vmPod, ids)
        }
        guard let pod else {
            // vmState is .stopping/.stopped/.idle: VM has not started or is already being stopped.
            // Record the container exit code and exit.
            let repExitCode: Int32 = lock.withLock {
                vmState = .stopped
                return containerStatuses.values.first(where: { $0.exitCode != 0 })?.exitCode ?? 0
            }
            // Injected path: ref ownership is with the host; do not CFRelease per-pod.
            writeExitFile(repExitCode, context: "early exit")
            if inProcess {
                // In-process: notify PodRuntime and return without terminating the process.
                onPodExited?(repExitCode)
                return
            }
            exit(0)
        }

        // Step 1: send SIGTERM to the PID1 of each running container (request graceful shutdown)
        if !runningIDs.isEmpty {
            logger.info("graceful stop: sending SIGTERM to containers",
                        metadata: ["grace": "\(gracePeriodSeconds)", "containers": "\(runningIDs)"])
            for id in runningIDs {
                do {
                    try await pod.killContainer(id, signal: .term)
                } catch {
                    logger.warning("graceful stop: SIGTERM failed",
                                   metadata: ["container": .string(id), "error": "\(error)"])
                }
            }
        }

        // Step 2: wait for the grace period. Exit early if all containers terminate first.
        if gracePeriodSeconds > 0 {
            logger.info("graceful stop: waiting for grace period",
                        metadata: ["grace": "\(gracePeriodSeconds)"])
            let deadlineNS = UInt64(gracePeriodSeconds) * 1_000_000_000
            let startNS = DispatchTime.now().uptimeNanoseconds
            while true {
                let stillRunning = lock.withLock {
                    containerStatuses.values.contains { $0.state == "running" }
                }
                if !stillRunning { break }
                let elapsed = DispatchTime.now().uptimeNanoseconds - startNS
                if elapsed >= deadlineNS { break }
                try? await Task.sleep(nanoseconds: min(100_000_000, deadlineNS - elapsed))
            }
        }

        // Step 3: send SIGKILL to containers still running after the grace period expires
        let remainingIDs = lock.withLock {
            containerStatuses.compactMap { id, entry in
                entry.state == "running" ? id : nil
            }
        }
        if !remainingIDs.isEmpty {
            logger.info("graceful stop: sending SIGKILL to remaining containers",
                        metadata: ["containers": "\(remainingIDs)"])
            for id in remainingIDs {
                do {
                    try await pod.killContainer(id, signal: .kill)
                } catch {
                    logger.warning("graceful stop: SIGKILL failed",
                                   metadata: ["container": .string(id), "error": "\(error)"])
                }
            }
            // Wait briefly after SIGKILL.
            try? await Task.sleep(nanoseconds: 200_000_000)
        }

        // Step 4: stop the VM
        logger.info("graceful stop: stopping VM")
        try? await pod.stop()
        let repExitCode: Int32 = lock.withLock {
            vmState = .stopped
            for key in containerStatuses.keys {
                if containerStatuses[key]?.state == "running" {
                    containerStatuses[key]?.state = "terminated"
                }
            }
            // Representative exit code: first non-zero value; 0 if all are zero.
            // For single-container Pods, this is exactly that container's exit code.
            // Injected path: ref ownership is with the host; do not CFRelease per-pod.
            return containerStatuses.values.first(where: { $0.exitCode != 0 })?.exitCode ?? 0
        }
        // The shim process always exits with code 0, so write the container exit code to a file
        // so PodRuntime can use it for lastState and restartPolicy evaluation.
        // (The file is written even in in-process mode for backward compatibility: keeps the readShimExitCode path alive.)
        writeExitFile(repExitCode, context: "normal stop")
        logger.info("VM stopped", metadata: ["container_exit_code": "\(repExitCode)"])
        if inProcess {
            onPodExited?(repExitCode)
            return
        }
        exit(0)
    }

    /// Writes the representative container exit code to exitFilePath (best-effort).
    private func writeExitFile(_ code: Int32, context: String) {
        do {
            try "\(code)\n".write(toFile: exitFilePath, atomically: true, encoding: .utf8)
            logger.info("graceful stop: exit file written",
                        metadata: ["path": .string(exitFilePath), "container_exit_code": "\(code)",
                                   "context": .string(context)])
        } catch {
            logger.error("graceful stop: failed to write exit file",
                         metadata: ["path": .string(exitFilePath), "error": "\(error)",
                                    "context": .string(context)])
        }
    }

    // MARK: - argv resolution

    /// Pure function that merges k8s command/args with the OCI image Entrypoint/Cmd to produce the execution argv.
    /// command overrides ENTRYPOINT; args overrides CMD (Docker/k8s semantics).
    ///   - command empty + args empty → imageEntrypoint + imageCmd
    ///   - command empty + args set  → imageEntrypoint + args (image Cmd discarded)
    ///   - command set  + args empty → command (image Cmd discarded)
    ///   - command set  + args set   → command + args
    /// Falls back to ["sh"] when everything is empty.
    static func resolveArgv(
        command: [String], args: [String],
        imageEntrypoint: [String], imageCmd: [String]
    ) -> [String] {
        let head = command.isEmpty ? imageEntrypoint : command
        let tail = args.isEmpty ? (command.isEmpty ? imageCmd : []) : args
        let argv = head + tail
        return argv.isEmpty ? ["sh"] : argv
    }

    // MARK: - VM boot

    @available(macOS 26.0, *)
    private func bootVM(request: ShimV1_CreatePodRequest) async throws -> ShimV1_CreatePodResponse {
        // --- Obtain the vmnet network (injected path only: ADR-0022 / M23 Stage A) ---
        // Use the vmnet_network_ref owned by the caller (run-node/PodRuntime) directly.
        // No netd connection or deserialization is performed. The host releases the ref in bulk.
        let refBox: VmnetRefBox
        // Effective subnet in ".0" form. Specified by the caller.
        let resolvedSubnet: String?
        // N-10: Gateway IP injected by the caller. When non-empty, overrides the hardcoded subnetBase.1.
        // PodRuntimeImpl passes nodeContext.gatewayIP so that the pod's default route
        // points to the node's gateway VM (ADR-0005 / ADR-0023 D-5).
        let injectedGateway: String?
        // IPv6 gateway injected by the caller. Nil when the vmnet network has no IPv6 prefix —
        // in that case ipv6Address/ipv6Gateway are omitted from the iface and IPv4-only behaviour
        // is fully preserved.
        let injectedIPv6Gateway: String?

        let source: VmnetSource = injectedVmnetSource
        switch source {
        case .injected(let injectedRef, let subnet, let gateway, let ipv6Gw):
            logger.info("vmnet (injected): using host-owned vmnet_network_ref", metadata: [
                "subnet": .string(subnet),
                "gateway": .string(gateway),
                "ipv6_gateway": .string(ipv6Gw ?? "nil"),
            ])
            refBox = injectedRef
            resolvedSubnet = subnet.isEmpty ? nil : subnet
            injectedGateway = gateway.isEmpty ? nil : gateway
            injectedIPv6Gateway = ipv6Gw
        }

        // --- Prepare artifacts ---
        let artifacts = URL(fileURLWithPath: request.artifactsDir, isDirectory: true)
        let imagesDir = artifacts.appendingPathComponent("images", isDirectory: true)
        let rootfsDir = artifacts.appendingPathComponent("rootfs", isDirectory: true)
        for dir in [imagesDir, rootfsDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let kernelURL = URL(fileURLWithPath: request.kernelPath)
        guard FileManager.default.fileExists(atPath: kernelURL.path) else {
            throw ShimError("kernel not found: \(kernelURL.path)")
        }
        let kernel = Kernel(path: kernelURL, platform: .linuxArm)

        let armPlatform = Platform(arch: "arm64", os: "linux")

        // --- Pull OCI images ---
        let store = try ImageStore(path: imagesDir)
        let vminitRef = "ghcr.io/apple/containerization/vminit:0.33.4"
        logger.info("pulling vminit...")
        let initImage = try await store.getInitImage(reference: vminitRef)
        let safeUID = request.podUID.replacingOccurrences(of: "/", with: "_")
        let initfsPath = rootfsDir.appendingPathComponent("shim-initfs-\(safeUID).img")
        try? FileManager.default.removeItem(at: initfsPath)
        let initfsMount = try await initImage.initBlock(at: initfsPath, for: .linuxArm)

        // Pull images and unpack rootfs for all containers (initContainers + containers).
        struct ContainerAsset {
            let spec: ShimV1_ContainerSpec
            let rootfsMount: Containerization.Mount
            let isInit: Bool
        }
        var assets: [ContainerAsset] = []
        for (isInit, specs) in [(true, request.initContainers), (false, request.containers)] {
            for spec in specs {
                let rawRef = spec.image.isEmpty ? "docker.io/library/alpine:3.21" : spec.image
                let imageRef = normalizeImageReference(rawRef)
                logger.info("resolving image", metadata: ["ref": .string(imageRef), "container": .string(spec.id)])
                // Skip network pull if the image is already in the local ImageStore.
                // Images locally imported via store.load() (e.g. the gw container) will hit here.
                let image: Containerization.Image
                if let cached = try? await store.get(reference: imageRef) {
                    logger.info("image found in local store", metadata: ["ref": .string(imageRef)])
                    image = cached
                } else {
                    logger.info("image not in local store, pulling", metadata: ["ref": .string(imageRef)])
                    do {
                        image = try await store.pull(reference: imageRef, platform: armPlatform)
                    } catch where isImagePullFailure(error) {
                        throw ImagePullError(image: imageRef, cause: error)
                    }
                }
                let rootfsPath = rootfsDir.appendingPathComponent("shim-rootfs-\(safeUID)-\(spec.id).img")
                try? FileManager.default.removeItem(at: rootfsPath)
                let rootfsMount = try await EXT4Unpacker(blockSizeInBytes: 512).unpack(
                    image, for: armPlatform, at: rootfsPath
                )
                // k8s command overrides the image ENTRYPOINT; args overrides image CMD.
                // When command is empty, always prepend the image ENTRYPOINT; args replaces image Cmd
                // (Docker/k8s semantics). When command is set, the image config is not needed.
                let finalArgs: [String]
                if !spec.command.isEmpty {
                    // command is set → fully overrides ENTRYPOINT. args are appended if present (image Cmd discarded).
                    finalArgs = Self.resolveArgv(
                        command: spec.command, args: spec.args,
                        imageEntrypoint: [], imageCmd: []
                    )
                } else {
                    // command not set → prepend the image ENTRYPOINT.
                    // If args are set, replace image Cmd with args; otherwise use image Cmd as-is.
                    let ociConfig = try await image.config(for: armPlatform)
                    finalArgs = Self.resolveArgv(
                        command: spec.command, args: spec.args,
                        imageEntrypoint: ociConfig.config?.entrypoint ?? [],
                        imageCmd: ociConfig.config?.cmd ?? []
                    )
                }
                // env: use the env from K8s if provided; otherwise guarantee at least PATH.
                let baseEnv = ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"]
                let cenv: [String] = spec.env.isEmpty ? baseEnv : spec.env

                // Use a copy of the spec with finalArgs/env written in.
                var patchedSpec = spec
                patchedSpec.command = finalArgs
                patchedSpec.args = []
                patchedSpec.env = cenv

                assets.append(ContainerAsset(
                    spec: patchedSpec,
                    rootfsMount: rootfsMount,
                    isInit: isInit
                ))
            }
        }

        // --- NATNetworkInterface ---
        // M14: automatic subnet alignment — derive the gateway from the actual subnet reported by netd first.
        // Fall back to deriving it from assignedIP only when netd does not return a subnet (legacy netd).
        let ipStr = request.assignedIP  // "192.168.x.y"
        let parts = ipStr.components(separatedBy: ".")
        let ipBase = parts.prefix(3).joined(separator: ".")
        let subnetBase: String
        if let netdSubnet = resolvedSubnet {
            // "x.x.x.0" → "x.x.x"
            let sp = netdSubnet.components(separatedBy: ".")
            subnetBase = sp.count == 4 ? sp.prefix(3).joined(separator: ".") : ipBase
            if subnetBase != ipBase {
                logger.warning("assignedIP does not match netd subnet — verify subnet alignment on the kanata side", metadata: [
                    "assigned_ip": .string(ipStr),
                    "netd_subnet": .string(netdSubnet),
                ])
            }
        } else {
            subnetBase = ipBase
        }
        // N-10: use the injected value (per-node gateway VM IP: .5/.6/.7 etc.) when injectedGateway is non-empty.
        // Fall back to subnetBase.1 (host bridge) only when it is empty (backward compatibility / tests).
        // ADR-0005 mandatory design requirement: "point the Pod VM's default route to the gateway."
        let gatewayIP = injectedGateway ?? "\(subnetBase).1"

        // IPv6: derive the ULA Pod address and gateway from the injected IPv6 gateway.
        //
        // Both ipv6Address and ipv6Gateway must be non-nil to enable IPv6 in the guest
        // (vminitd's routeAddDefault adds the IPv6 default route only when ipv6Address is set).
        // When the prefix is unavailable (injectedIPv6Gateway == nil), both are left nil and
        // the VM boots in IPv4-only mode — full backward compatibility is preserved.
        //
        // Prefix reconstruction: the gateway is always prefix::1 or prefix::<n>, so the /64
        // network prefix is recovered via deriveIPv6Prefix(fromGateway:) and fed to IPv6Deriver.
        let ipv6Address: CIDRv6?
        let ipv6Gateway: IPv6Address?
        if let gw6 = injectedIPv6Gateway,
           let prefix6 = deriveIPv6Prefix(fromGateway: gw6),
           let derivedAddr = KanataCore.IPv6Deriver.podIPv6(ipv4: ipStr, prefix: prefix6),
           let cidr6 = try? CIDRv6("\(derivedAddr)/64"),
           let gw6Addr = try? IPv6Address(gw6) {
            ipv6Address = cidr6
            ipv6Gateway = gw6Addr
        } else {
            ipv6Address = nil
            ipv6Gateway = nil
        }

        // Use VmnetNetwork.Interface (containerization 0.33.4 API) to support IPv6.
        // Argument order: reference first, then ipv4Address/ipv4Gateway, then optional ipv6 fields.
        let iface = VmnetNetwork.Interface(
            reference: refBox.ref,
            ipv4Address: try CIDRv4("\(ipStr)/24"),
            ipv4Gateway: try IPv4Address(gatewayIP),
            ipv6Address: ipv6Address,
            ipv6Gateway: ipv6Gateway
        )

        // --- Boot LinuxPod ---
        // VM memory: take the maximum memoryBytes across all containers (already includes kernel
        // overhead and floor; set by Resolver.swift).  Fall back to 512 MiB when all containers
        // report 0 (e.g. backward-compat callers that do not set the field).
        let allContainerSpecs = request.initContainers + request.containers
        let requestedMemory = allContainerSpecs.map(\.memoryBytes).max() ?? 0
        let vmMemoryInBytes: UInt64 = requestedMemory > 0 ? UInt64(requestedMemory) : 512 * 1024 * 1024

        let vmName = "kanata-\(safeUID)"
        let vmm = VZVirtualMachineManager(kernel: kernel, initialFilesystem: initfsMount)
        let pod = try LinuxPod(vmName, vmm: vmm, logger: logger) { config in
            config.cpus = 1
            config.memoryInBytes = vmMemoryInBytes
            config.hostname = vmName
            config.interfaces = [iface]
        }

        // Register all containers before create() (LinuxPod requirement: all addContainer calls must precede create()).
        //
        // A single virtiofs device is created per unique hostPath, and its ro/rw setting is shared.
        // Effective ro per volume = ro only when every container that references the volume mounts it ro
        // (union-rw: if even one container mounts it rw, the device is rw).
        // Pre-compute the cross-container effectiveRO map here before passing it to addContainer.
        let allSpecs = assets.map(\.spec)
        let effectiveRO = computeEffectiveRO(allSpecs: allSpecs, volumes: request.volumes)

        // Base path for the log directory (<run-dir>/pods/<uid>/logs/).
        // Disable log capture when run_dir is empty (backward compatibility).
        let logBase: String? = request.runDir.isEmpty
            ? nil
            : "\(request.runDir)/pods/\(request.podUID)/logs"

        if let logBase {
            try FileManager.default.createDirectory(atPath: logBase, withIntermediateDirectories: true)
        }

        // kanata-probe virtiofs share: mount the host-side directory at /run/kanata/bin in all containers as ro.
        // Skip injection when probeBinDir is empty (backward compatibility / tests).
        let kanataProbeMounts: [Containerization.Mount] =
            request.probeBinDir.isEmpty ? [] : [
                Mount.share(
                    source: request.probeBinDir,
                    destination: "/run/kanata/bin",
                    options: ["ro"]
                )
            ]

        for asset in assets {
            let spec = asset.spec
            let volumeMounts = buildVolumeMounts(
                containerSpec: spec,
                volumes: request.volumes,
                effectiveRO: effectiveRO
            )
            // Multiplex stdout and stderr into the same CRI log file.
            // Capture is disabled when logBase is nil (run_dir not set).
            let criLog: CRILogFile? = logBase.map {
                CRILogFile(path: "\($0)/\(spec.id).log")
            }
            // Create an empty log file at container startup (CRI compliance).
            // Without this, kubectl logs returns 404 for containers that produce no output.
            criLog?.ensureCreated()
            try await pod.addContainer(spec.id, rootfs: asset.rootfsMount) { config in
                config.process.arguments = spec.command
                config.process.environmentVariables = spec.env
                if !spec.workingDir.isEmpty {
                    config.process.workingDirectory = spec.workingDir
                }
                config.mounts += volumeMounts
                config.mounts += kanataProbeMounts
                if let criLog {
                    config.process.stdout = criLog.stdoutWriter
                    config.process.stderr = criLog.stderrWriter
                }
            }
        }

        try await pod.create()

        // Generate the resolv.conf content.
        let resolvConfContent = buildResolvConf(dns: request.dnsConfig, namespace: request.namespace)
        logger.info("resolv.conf generated",
                    metadata: ["policy": .string(request.dnsConfig.policy), "len": "\(resolvConfContent.count)"])

        // Run initContainers sequentially: do not proceed until each init exits with code 0.
        for asset in assets where asset.isInit {
            let cid = asset.spec.id
            lock.withLock { containerStatuses[cid]?.state = "running" }
            logger.info("starting initContainer", metadata: ["id": .string(cid)])
            try await pod.startContainer(cid)

            // Inject resolv.conf (best-effort: container startup continues even on failure).
            await injectResolvConf(pod: pod, containerID: cid, content: resolvConfContent)

            // Wait for PID 1 to exit via waitContainer.
            let status = try await pod.waitContainer(cid)
            lock.withLock {
                containerStatuses[cid] = ContainerStatusEntry(
                    state: "terminated",
                    exitCode: status.exitCode,
                    reason: ""
                )
            }
            logger.info("initContainer exited", metadata: [
                "id": .string(cid),
                "exit_code": "\(status.exitCode)",
            ])
            guard status.exitCode == 0 else {
                throw ShimError("initContainer \(cid) failed with exit code \(status.exitCode)")
            }
        }

        // Start all main containers.
        for asset in assets where !asset.isInit {
            let cid = asset.spec.id
            lock.withLock { containerStatuses[cid]?.state = "running" }
            logger.info("starting container", metadata: ["id": .string(cid)])
            try await pod.startContainer(cid)

            // Inject resolv.conf (best-effort).
            await injectResolvConf(pod: pod, containerID: cid, content: resolvConfContent)
        }

        let now = Int64(Date().timeIntervalSince1970)
        lock.withLock {
            vmState = .running
            vmPod = pod
            vmnetRef = refBox
            bootTime = now
        }

        logger.info("VM booted", metadata: [
            "vm": .string(vmName),
            "ip": .string(ipStr),
            "boot_time": "\(now)",
        ])

        // Monitor PID 1 exit for each main container via waitContainer.
        // When all main containers are terminated, stop the VM and transition vmState to stopped.
        // This ensures a Pod with restartPolicy: Never transitions to phase Succeeded on clean exit.
        let appContainerIDs = assets.filter { !$0.isInit }.map(\.spec.id)
        for asset in assets where !asset.isInit {
            let cid = asset.spec.id
            Task { [weak self] in
                guard let self else { return }
                do {
                    let status = try await pod.waitContainer(cid)
                    self.lock.withLock {
                        self.containerStatuses[cid] = ContainerStatusEntry(
                            state: "terminated",
                            exitCode: status.exitCode,
                            reason: ""
                        )
                    }
                    self.logger.info("container exited", metadata: [
                        "id": .string(cid),
                        "exit_code": "\(status.exitCode)",
                    ])
                } catch {
                    self.lock.withLock {
                        self.containerStatuses[cid] = ContainerStatusEntry(
                            state: "terminated",
                            exitCode: -1,
                            reason: "\(error)"
                        )
                    }
                    self.logger.warning("container wait error", metadata: [
                        "id": .string(cid),
                        "error": "\(error)",
                    ])
                }
                // Check whether all main containers are terminated; stop the VM if so.
                let allDone = self.lock.withLock {
                    appContainerIDs.allSatisfy { id in
                        self.containerStatuses[id]?.state == "terminated"
                    }
                }
                if allDone {
                    self.logger.info("all app containers exited — stopping VM")
                    await self.requestStop(gracePeriodSeconds: 0)
                }
            }
        }

        var resp = ShimV1_CreatePodResponse()
        resp.podUID = request.podUID
        resp.assignedIP = ipStr
        resp.bootTime = now
        return resp
    }

    // MARK: - Volume helpers

    // Compute per-hostPath effective ro across all containers.
    //
    // A single virtiofs device is created per unique hostPath, and its ro/rw setting is shared.
    // Effective ro = ro only when every mount of that volume across all containers is ro
    // (union-rw: if even one mount is rw, the device is rw).
    //
    // Known limitation: per-container ro specifications are not enforced at the guest bind-mount level.
    // When the shared device is rw, containers specified as ro can technically still write to it.
    // Volumes with a single consumer where all containers mount ro (e.g. ConfigMap/Secret) will be correctly ro.
    // See docs/adr/0009-createpod-sync-model-and-phase-granularity.md for details.
    private func computeEffectiveRO(
        allSpecs: [ShimV1_ContainerSpec],
        volumes: [ShimV1_VolumeSpec]
    ) -> [String: Bool] {
        let volumeMap = Dictionary(uniqueKeysWithValues: volumes.map { ($0.name, $0) })
        // hostPath → allRO: whether all containers mounting this path do so as ro
        var allRO: [String: Bool] = [:]
        for spec in allSpecs {
            for vm in spec.volumeMounts {
                guard let volSpec = volumeMap[vm.name], !volSpec.hostPath.isEmpty else { continue }
                let hostPath = volSpec.hostPath
                let thisRO = vm.readOnly || volSpec.readOnly
                if let existing = allRO[hostPath] {
                    // If even one is rw, the result is false (rw wins).
                    allRO[hostPath] = existing && thisRO
                } else {
                    allRO[hostPath] = thisRO
                }
            }
        }
        return allRO
    }

    // Generate a list of Mount.share entries from VolumeMount specs.
    // effectiveRO: output of computeEffectiveRO. hostPath → effective ro at the device level.
    //
    // subPath: when vm.subPath is non-empty, the virtiofs share source is narrowed to
    //   hostPath/subPath rather than the whole volume directory.
    // This lets a configMap key (or a sub-directory) appear at exactly the container's mountPath.
    // Note: Containerization's Mount.share accepts a file path as source (virtiofs can share a
    // single file); no staging directory workaround is needed on macOS 26 / Containerization 0.33+.
    private func buildVolumeMounts(
        containerSpec: ShimV1_ContainerSpec,
        volumes: [ShimV1_VolumeSpec],
        effectiveRO: [String: Bool]
    ) -> [Containerization.Mount] {
        let volumeMap = Dictionary(uniqueKeysWithValues: volumes.map { ($0.name, $0) })
        return containerSpec.volumeMounts.compactMap { vm in
            guard let volSpec = volumeMap[vm.name], !volSpec.hostPath.isEmpty else {
                logger.warning("volume not found or hostPath empty", metadata: ["volume": .string(vm.name)])
                return nil
            }
            // Narrow the share source to a specific file/subdir when subPath is set.
            let shareSource = vm.subPath.isEmpty
                ? volSpec.hostPath
                : "\(volSpec.hostPath)/\(vm.subPath)"
            // Use the cross-container effective value for device-level ro.
            // For subPath mounts the effectiveRO key is still the base hostPath (volume-level),
            // because the ro decision is made at volume granularity in computeEffectiveRO.
            let deviceRO = effectiveRO[volSpec.hostPath] ?? (vm.readOnly || volSpec.readOnly)
            return Mount.share(
                source: shareSource,
                destination: vm.mountPath,
                options: deviceRO ? ["ro"] : []
            )
        }
    }

    // MARK: - resolv.conf injection

    /// Writes the resolv.conf content to /etc/resolv.conf inside the container.
    /// Launches kanata-probe writefile directly via execve and passes the content on stdin.
    /// Works with distroless/scratch images because it does not depend on sh/printf.
    /// Container startup continues even if the write fails (best-effort).
    @available(macOS 26.0, *)
    private func injectResolvConf(pod: LinuxPod, containerID: String, content: String) async {
        guard !content.isEmpty else { return }
        do {
            // stdin bridge: pipe the resolv.conf content as a single Data chunk
            let (stdinStream, stdinCont) = AsyncStream<Data>.makeStream()
            if let data = content.data(using: .utf8) {
                stdinCont.yield(data)
            }
            stdinCont.finish()
            let stdinReader = GRPCStdinReader(stream: stdinStream)

            let stdoutAcc = DataAccumulator()
            let stderrAcc = DataAccumulator()
            let process = try await pod.execInContainer(
                containerID,
                processID: "resolv-conf-\(UUID().uuidString)"
            ) { config in
                // kanata-probe writefile: write stdin content to --path
                config.arguments = [Self.kanataProbePath, "writefile", "--path", "/etc/resolv.conf"]
                config.stdin = stdinReader
                config.stdout = ClosureWriter { data in stdoutAcc.append(data) }
                config.stderr = ClosureWriter { data in stderrAcc.append(data) }
            }
            try await process.start()
            let status = try await process.wait()
            try await process.delete()
            if status.exitCode != 0 {
                let stderr = String(data: stderrAcc.data, encoding: .utf8) ?? ""
                logger.warning("injectResolvConf: exec failed",
                               metadata: ["container": .string(containerID), "exit": "\(status.exitCode)",
                                          "stderr": .string(stderr.prefix(200).description)])
            } else {
                logger.debug("injectResolvConf: /etc/resolv.conf written",
                             metadata: ["container": .string(containerID)])
            }
        } catch {
            logger.warning("injectResolvConf: exception",
                           metadata: ["container": .string(containerID), "error": "\(error)"])
        }
    }

    /// Generates resolv.conf content from the DNS policy and configuration.
    ///
    /// dnsPolicy:
    ///   - ClusterFirst / ClusterFirstWithHostNet: add clusterDNS (10.96.0.10) as a nameserver
    ///   - Default: use the host resolv.conf (returns empty because the shim cannot read the host resolv.conf)
    ///   - None: use only dnsConfig
    ///
    /// dnsConfig overrides:
    ///   - If nameservers is non-empty, append them as additional nameservers even with ClusterFirst
    ///   - If searches is non-empty, replace the generated search domains
    ///   - If options is non-empty, append to the options line
    private func buildResolvConf(dns: ShimV1_DNSConfig, namespace: String) -> String {
        let clusterDNS = dns.clusterDNS.isEmpty ? "10.96.0.10" : dns.clusterDNS
        let clusterDomain = dns.clusterDomain.isEmpty ? "cluster.local" : dns.clusterDomain

        var nameservers: [String] = []
        var searches: [String] = []
        var options: [String] = []

        switch dns.policy {
        case "None":
            nameservers = dns.nameservers
            searches = dns.searches
            options = dns.options
        case "Default":
            // Should use the host resolv.conf, but it is not accessible from the shim side,
            // so fall back to using the cluster DNS like ClusterFirst (best-effort).
            nameservers = [clusterDNS] + dns.nameservers
            if dns.searches.isEmpty {
                searches = defaultSearchDomains(namespace: namespace, clusterDomain: clusterDomain)
            } else {
                searches = dns.searches
            }
            options = defaultOptions(overrides: dns.options)
        default:  // ClusterFirst / ClusterFirstWithHostNet
            nameservers = [clusterDNS] + dns.nameservers
            if dns.searches.isEmpty {
                searches = defaultSearchDomains(namespace: namespace, clusterDomain: clusterDomain)
            } else {
                searches = dns.searches
            }
            options = defaultOptions(overrides: dns.options)
        }

        var lines: [String] = []
        for ns in nameservers {
            lines.append("nameserver \(ns)")
        }
        if !searches.isEmpty {
            lines.append("search \(searches.joined(separator: " "))")
        }
        if !options.isEmpty {
            lines.append("options \(options.joined(separator: " "))")
        }
        if lines.isEmpty { return "" }
        return lines.joined(separator: "\n") + "\n"
    }

    private func defaultSearchDomains(namespace: String, clusterDomain: String) -> [String] {
        [
            "\(namespace).svc.\(clusterDomain)",
            "svc.\(clusterDomain)",
            clusterDomain,
        ]
    }

    private func defaultOptions(overrides: [String]) -> [String] {
        var opts = overrides
        if !opts.contains(where: { $0.hasPrefix("ndots:") }) {
            opts.insert("ndots:5", at: 0)
        }
        return opts
    }
}

// MARK: - Helpers

/// Derives a /64 ULA prefix string from an IPv6 gateway address.
///
/// The gateway address is always the first address of the /64 prefix (e.g. "fd00:0:0:d2::1").
/// This function reconstructs the prefix by zeroing the host part of the last 64 bits.
///
/// Examples:
///   "fd00:0:0:d2::1"  → "fd00:0:0:d2::/64"
///   "fd00:0:0:d2::5"  → "fd00:0:0:d2::/64"
///
/// Returns nil when the input cannot be parsed as a valid IPv6 address.
func deriveIPv6Prefix(fromGateway gateway: String) -> String? {
    // Expand the address, split on ":", keep the first 4 groups (64 bits = network part for /64).
    // Normalise by parsing into 8 groups via a simple expansion heuristic.
    // Strategy: find "::" and expand it; take the first 4 groups; reassemble as "xxxx:xxxx:xxxx:xxxx::/64".
    var expanded = gateway
    // Replace "::" with the appropriate number of zero groups.
    if let rangeOfDouble = gateway.range(of: "::") {
        let before = String(gateway[gateway.startIndex..<rangeOfDouble.lowerBound])
        let after  = String(gateway[rangeOfDouble.upperBound...])
        let beforeGroups = before.isEmpty ? [] : before.components(separatedBy: ":")
        let afterGroups  = after.isEmpty  ? [] : after.components(separatedBy: ":")
        let missingCount = 8 - beforeGroups.count - afterGroups.count
        let zeros = Array(repeating: "0", count: max(missingCount, 0))
        expanded = (beforeGroups + zeros + afterGroups).joined(separator: ":")
    }
    let groups = expanded.components(separatedBy: ":")
    guard groups.count == 8 else { return nil }
    // Take the first 4 groups (network /64 portion) and zero the last 4 (host portion).
    let networkGroups = groups.prefix(4)
    // Reconstruct as "xxxx:xxxx:xxxx:xxxx::/64".
    return networkGroups.joined(separator: ":") + "::/64"
}

struct ShimError: Error, CustomStringConvertible {
    let description: String
    init(_ desc: String) { self.description = desc }
}

/// Thrown by `bootVM` when `store.pull` fails for a container image.
/// Carries the image reference so the caller can surface it as ErrImagePull.
public struct ImagePullError: Error, CustomStringConvertible {
    public let image: String
    public let cause: any Error
    public var description: String { "image pull failed: \(image): \(cause)" }
}

/// Returns true when the given error signals a container-image pull failure
/// (`RegistryClient.Error.invalidStatus` with a 4xx HTTP code, or
/// `ContainerizationError(.notFound, …)`).
///
/// Extracted as a free function so it can be unit-tested without network I/O.
public func isImagePullFailure(_ error: any Error) -> Bool {
    if let e = error as? RegistryClient.Error,
       case .invalidStatus(_, let status, _) = e {
        return status.code >= 400 && status.code < 500
    }
    if let e = error as? ContainerizationError, e.code == .notFound {
        return true
    }
    return false
}

// MARK: - DataAccumulator / ClosureWriter (exec output buffers)

final class DataAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var _data = Data()
    func append(_ d: Data) { lock.lock(); defer { lock.unlock() }; _data.append(d) }
    var data: Data { lock.lock(); defer { lock.unlock() }; return _data }
}

final class ClosureWriter: Containerization.Writer, @unchecked Sendable {
    private let handler: @Sendable (Data) -> Void
    private let lock = NSLock()
    private var closed = false

    init(_ handler: @Sendable @escaping (Data) -> Void) { self.handler = handler }

    func write(_ data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        handler(data)
    }

    func close() throws {
        lock.lock(); defer { lock.unlock() }
        closed = true
    }
}

// VmnetRefBox has been moved to the VmnetSupport module (M23 Stage A).

func withTimeout<T: Sendable>(
    nanoseconds: UInt64,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: nanoseconds)
            throw CancellationError()
        }
        let result = try await group.next()!
        group.cancelAll()
        return result
    }
}

// MARK: - Concurrency helpers

// Wrapper for passing a non-Sendable value across a Sendable boundary when used from a single Task.
// The caller must guarantee that no concurrent access from multiple Tasks occurs.
final class UncheckedSendableBox<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

// MARK: - Exec I/O Adapters

// Bridge for forwarding stdout/stderr Data to the gRPC response stream.
// Containerization's Writer is called synchronously while RPCWriter is async, so AsyncStream acts as an intermediary.
enum ExecOutputChunk: Sendable {
    case stdout(Data)
    case stderr(Data)
}

final class ExecOutputBridge: @unchecked Sendable {
    private let cont: AsyncStream<ExecOutputChunk>.Continuation
    let stream: AsyncStream<ExecOutputChunk>

    init() {
        (stream, cont) = AsyncStream<ExecOutputChunk>.makeStream()
    }

    func makeWriter(isStdout: Bool) -> ExecChunkWriter {
        ExecChunkWriter(bridge: self, isStdout: isStdout)
    }

    func yield(_ chunk: ExecOutputChunk) {
        cont.yield(chunk)
    }

    func finish() {
        cont.finish()
    }
}

// Implements Containerization.Writer to write into ExecOutputBridge.
final class ExecChunkWriter: Containerization.Writer, @unchecked Sendable {
    private let bridge: ExecOutputBridge
    private let isStdout: Bool

    init(bridge: ExecOutputBridge, isStdout: Bool) {
        self.bridge = bridge
        self.isStdout = isStdout
    }

    func write(_ data: Data) throws {
        bridge.yield(isStdout ? .stdout(data) : .stderr(data))
    }

    func close() throws {
        // bridge.finish() is called after process.wait() completes. Nothing to do here.
    }
}

// Converts stdin chunks from the gRPC client into a Containerization ReaderStream.
final class GRPCStdinReader: Containerization.ReaderStream, @unchecked Sendable {
    private let underlying: AsyncStream<Data>

    init(stream: AsyncStream<Data>) {
        self.underlying = stream
    }

    func stream() -> AsyncStream<Data> {
        underlying
    }
}
