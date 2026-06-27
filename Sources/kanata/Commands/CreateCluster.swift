// Sources/kanata/Commands/CreateCluster.swift
//
// kanata create cluster <name> [flags]
// ADR-0021 §C-2: Subcommand for creating a cluster.
// ADR-0023 N-11: Extended so that --config <yaml> can declare a multi-node cluster.

import ArgumentParser
import ClusterManager
import ControlPlane
import Foundation
import KanataCore
import Logging
import SwiftkubeClient
import VmnetSupport

/// `kanata create cluster <name>` — Creates a new cluster and registers it with launchd.
struct CreateCluster: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cluster",
        abstract: "Create a new kanata cluster."
    )

    @Argument(help: "Cluster name ([a-z0-9-], max 63 chars).")
    var name: String

    /// kind-compatible YAML config file. If omitted, defaults to a single node (host control-plane only).
    /// ADR-0023 D-2: Accepts kind: Cluster / nodes[].role: control-plane|worker.
    @Option(
        name: .customLong("config"), help: "Path to a kind-compatible cluster config YAML (optional). Omit for single-node (host control-plane only)."
    )
    var configPath: String = ""

    /// Pod subnet. If omitted, SubnetAllocator auto-allocates from the 192.168.100.0–199.0 range.
    @Option(help: "Pod subnet base (default: auto-allocate from 192.168.100.0/24 range).")
    var podSubnet: String = ""

    /// kubelet port. If omitted, the smallest available port is auto-allocated from the 10250–10349 range.
    @Option(help: "kubelet port (default: auto-allocate from 10250+).")
    var kubeletPort: Int = 0

    @Option(help: "Path to the Linux kernel image.")
    var kernelPath: String = ".artifacts/kernel/vmlinux"

    @Option(help: "Path to the NAT-enabled kernel image for the gateway VM.")
    var natKernelPath: String = ".artifacts/nat-kernel/vmlinux"

    @Option(help: "Directory for OCI image cache and rootfs images.")
    var artifactsDir: String = ".artifacts"

    @Option(help: "Node name (default: hostname).")
    var nodeName: String = ProcessInfo.processInfo.hostName

    /// Whether to wait for the control plane to start.
    /// Pass --no-wait to use the legacy fire-and-forget behavior.
    @Flag(inversion: .prefixedNo, help: "Wait for control plane to be ready before returning (default: true). Use --no-wait for fire-and-forget.")
    var wait: Bool = true

    /// Timeout in seconds for waiting for the control plane.
    @Option(help: "Timeout in seconds to wait for control plane readiness (default: 300).")
    var timeout: Int = 300

    /// Absolute path to the directory containing the kanata-probe binary. Auto-detected from brew/dev layout if omitted.
    @Option(help: "Directory containing the kanata-probe binary (default: auto-detect brew/dev layout).")
    var probeBinDir: String = ""

    /// Absolute path to the gw-image OCI Layout directory. Auto-detected from brew/dev layout if omitted.
    @Option(help: "Directory containing the gw-image OCI layout (default: auto-detect brew/dev layout).")
    var gwImageDir: String = ""

    mutating func run() async throws {
        // Root guard: the gui/<uid> domain and ~/.kanata require a login session.
        // root (uid 0) has no GUI session, so `launchctl bootstrap gui/0` would fail.
        // Additionally, PKI/kubeconfig would be written to /var/root/ and become inaccessible to normal users.
        // The Makefile is responsible for stripping sudo before calling this:
        // `make install-dev` (with sudo) → `make create-cluster` (without sudo).
        if getuid() == 0 {
            throw ValidationError(
                "create cluster must run as your normal user, not root. "
                    + "launchd's gui/<uid> domain and ~/.kanata require your login session. "
                    + "Run: `make install-dev` (with sudo) then `make create-cluster` (without sudo)."
            )
        }

        let logger = Logger(label: "kanata.create-cluster")

        // 1. Validation + ClusterPaths construction
        try ClusterPaths.validate(name: name)
        let paths = try ClusterPaths(name: name)

        // 2. Duplicate check
        let registry = ClusterRegistry()
        if try await registry.get(name: name) != nil {
            throw ValidationError("cluster '\(name)' already exists")
        }

        // 3. Parse --config YAML → ClusterConfig (hasControlPlane + workerCount).
        //    If omitted, defaults to 1 node (host control-plane only) for backward compatibility.
        let clusterConfig: ClusterConfig
        if !configPath.isEmpty {
            let yamlContent: String
            do {
                yamlContent = try String(contentsOfFile: configPath, encoding: .utf8)
            } catch {
                throw ValidationError("failed to read config file '\(configPath)': \(error)")
            }
            let parser = ClusterConfigParser(logger: logger)
            do {
                clusterConfig = try parser.parse(yamlContent)
            } catch {
                throw ValidationError("invalid cluster config '\(configPath)': \(error)")
            }
        } else {
            // --config omitted = 1 node (backward compatible)
            clusterConfig = ClusterConfig(hasControlPlane: true, workerCount: 0)
        }

        // Determine the logical node count from the config.
        // There is always exactly 1 control-plane (the host node). Workers = workerCount.
        let totalNodeCount = 1 + clusterConfig.workerCount

        // 4. Finalize subnet
        let subnet: String
        if !podSubnet.isEmpty {
            subnet = podSubnet
        } else {
            let existing = try await registry.list()
            let usedSubnets = Set(existing.map(\.subnet))
            subnet = try SubnetAllocator.allocate(
                usedSubnets: usedSubnets,
                isAvailable: { candidate in
                    guard #available(macOS 26.0, *) else { return true }
                    return VmnetNetworkOwner.isSubnetAvailable(subnet: candidate)
                }
            )
        }

        // 5. Finalize the kubelet port band.
        //    Multi-node requires totalNodeCount consecutive ports (base through base+nodeCount-1).
        //    ADR-0023 D-3: control-plane=base, worker1=base+1, worker2=base+2, …
        let resolvedKubeletPort: Int
        if kubeletPort != 0 {
            // Explicitly specified: verify all ports in the band are available at the OS level.
            for offset in 0..<totalNodeCount {
                let port = kubeletPort + offset
                guard KubeletPortAllocator.isPortAvailable(port) else {
                    throw ValidationError(
                        "kubelet port \(port) (base=\(kubeletPort) + offset \(offset)) is already in use. "
                            + "Free it (see docs/user/troubleshooting.md) or choose a different --kubelet-port."
                    )
                }
            }
            resolvedKubeletPort = kubeletPort
        } else {
            let existing = try await registry.list()
            let usedPorts = Set(existing.map(\.kubeletPort))
            // usedNodeCounts: dictionary mapping each cluster's base port → node count
            let usedNodeCounts: [Int: Int] = existing.reduce(into: [:]) { dict, desc in
                dict[desc.kubeletPort] = desc.nodes.count
            }
            if totalNodeCount == 1 {
                // Single node: allocate 1 port using the existing allocate (backward compatible)
                resolvedKubeletPort = try KubeletPortAllocator.allocate(usedPorts: usedPorts)
            } else {
                // Multi-node: reserve a contiguous port band with allocateBand
                resolvedKubeletPort = try KubeletPortAllocator.allocateBand(
                    usedPorts: usedPorts,
                    usedNodeCounts: usedNodeCounts,
                    count: totalNodeCount
                )
            }
        }

        // 5b. Build the NodeDescriptor array (ADR-0023 D-3 / D-7).
        //    - control-plane (host): name=nodeName, role=.controlPlane, port=base, gateway=subnet.5
        //    - worker i (1-indexed): name=<cluster>-worker[i], role=.worker, port=base+i, gateway=subnet.(5+i)
        //
        // extraPortMappings distribution:
        //   clusterConfig.nodePortMappings corresponds to YAML nodes[] order (control-plane=0, worker1=1, ...).
        //   Out-of-range indices are treated as empty arrays (safe fallback when --config is omitted or node is absent).
        let subnetPrefix = subnet.split(separator: ".").prefix(3).map(String.init).joined(separator: ".")
        var nodeDescriptors: [NodeDescriptor] = []

        /// Safe accessor for nodePortMappings. Returns [] for out-of-range indices.
        func portMappings(at index: Int) -> [ExtraPortMapping] {
            guard index < clusterConfig.nodePortMappings.count else { return [] }
            return clusterConfig.nodePortMappings[index]
        }

        // control-plane node (nodePortMappings index 0)
        nodeDescriptors.append(
            NodeDescriptor(
                name: nodeName,
                role: .controlPlane,
                kubeletPort: resolvedKubeletPort,
                gatewayIP: "\(subnetPrefix).5",
                extraPortMappings: portMappings(at: 0)
            ))

        // worker nodes (nodePortMappings index 1,2,...)
        for index in 1...max(1, clusterConfig.workerCount) where index <= clusterConfig.workerCount {
            let workerName = index == 1 ? "\(name)-worker" : "\(name)-worker\(index)"
            nodeDescriptors.append(
                NodeDescriptor(
                    name: workerName,
                    role: .worker,
                    kubeletPort: resolvedKubeletPort + index,
                    gatewayIP: "\(subnetPrefix).\(5 + index)",
                    extraPortMappings: portMappings(at: index)
                ))
        }

        // 5c. Detect hostPort conflicts within the same cluster.
        //    Fail cluster creation if any listenAddress:hostPort pair is duplicated.
        //    TODO: Cross-cluster conflict detection is a future task (detected by EADDRINUSE when HostPortProxy starts).
        var seenHostPorts: [String: String] = [:]  // "listenAddr:hostPort" → "nodeName"
        for node in nodeDescriptors {
            for mapping in node.extraPortMappings {
                let key = "\(mapping.listenAddress):\(mapping.hostPort)"
                if let conflict = seenHostPorts[key] {
                    throw ValidationError(
                        "extraPortMappings has a hostPort conflict: "
                            + "\(mapping.listenAddress):\(mapping.hostPort) is specified in both "
                            + "'\(conflict)' and '\(node.name)'. "
                            + "The listenAddress:hostPort pair must be unique within a cluster."
                    )
                }
                seenHostPorts[key] = node.name
            }
        }

        // 6a. Build ClusterDescriptor + persist (status: .creating)
        var descriptor = ClusterDescriptor(
            name: name,
            subnet: subnet,
            kubeletPort: resolvedKubeletPort,
            contextName: paths.contextName,
            nodeLabel: paths.nodeLabel,
            stateDir: paths.stateDir,
            createdAt: Date(),
            status: .creating,
            nodes: nodeDescriptors
        )
        try await registry.add(descriptor)

        // 6. Create directories (stateDir, runDir, pkiDir, staticPodsDir, coreDNSConfigDir,
        //    storageDir, etcdDataDir, storage/pv parent)
        let fm = FileManager.default
        for dir in [
            paths.stateDir, paths.runDir, paths.pkiDir, paths.staticPodsDir, paths.coreDNSConfigDir,
            paths.storageDir, paths.etcdDataDir, "\(paths.storageDir)/pv",
        ] {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }

        // 7. Resolve binary paths + convert kernel/artifact paths to absolute.
        // ADR-0022 (M23 Stage C): pod-host integration removes netd.
        //   - Old flow: netd bootstrap → fetch actual subnet via XPC → generate PKI with that subnet.
        //   - New flow: use the assigned subnet (descriptor.subnet from SubnetAllocator) directly for PKI.
        //     run-node owns exactly one vmnet network in-process using the same subnet as a hint,
        //     and verifies on its side that the read-back value matches the assigned subnet (prevents silent mismatch).
        // Use ExecutableResolver for robust resolution since argv[0] may not resolve to a real path.
        let kanataBinaryPath = try ExecutableResolver.resolveKanata(argv0: CommandLine.arguments[0])

        // artifacts-dir is the writable directory for OCI cache and rootfs output.
        // In a brew install, .artifacts does not exist in cwd (and the read-only brew prefix cannot be written to),
        // so if the value is the default and .artifacts does not exist in cwd, redirect to the per-cluster writable directory.
        // In dev (where .artifacts exists in the repo cwd), behavior is unchanged.
        var artifactsDirInput = artifactsDir
        if artifactsDir == ".artifacts" {
            let cwdArtifacts = "\(FileManager.default.currentDirectoryPath)/.artifacts"
            if !fm.fileExists(atPath: cwdArtifacts) {
                artifactsDirInput = "\(paths.stateDir)/artifacts"
                try fm.createDirectory(atPath: artifactsDirInput, withIntermediateDirectories: true)
            }
        }

        // kernel/nat-kernel/artifacts-dir defaults are relative paths, so they are made absolute
        // relative to the cwd at kanata startup (the plist's WorkingDirectory is the cluster state directory,
        // so resolving from there would yield nonexistent paths). If kernel/nat-kernel are not found in cwd,
        // they fall back to the brew layout (<binDir>/../share/kanata/...).
        // If resolution fails, it throws here and bootstrap is never entered.
        let resolvedArtifacts = try ArtifactPaths.resolve(
            kernelPath: kernelPath,
            natKernelPath: natKernelPath,
            artifactsDir: artifactsDirInput,
            baseDir: FileManager.default.currentDirectoryPath,
            kanataBinaryPath: kanataBinaryPath
        )

        // Resolve the probe binary directory. Fail fast here if the probe does not exist.
        let resolvedProbeDir = try ProbePathResolver.resolve(
            explicit: probeBinDir,
            kanataBinaryPath: kanataBinaryPath,
            baseDir: FileManager.default.currentDirectoryPath
        )

        // Resolve the gw-image OCI Layout. Even if not found, the gateway can fall back to registry pull,
        // so do not fail fast; pass an empty string (re-resolved on the run-node side).
        let resolvedGwImageDir =
            (try? GwImagePathResolver.resolve(
                explicit: gwImageDir,
                kanataBinaryPath: kanataBinaryPath,
                baseDir: FileManager.default.currentDirectoryPath
            )) ?? ""

        // 8. Write node plist (ADR-0022: netd plist removed; only a single node job)
        let nodePlist = LaunchdManager.nodePlistContent(
            paths: paths,
            descriptor: descriptor,
            kanataBinaryPath: kanataBinaryPath,
            probeBinDir: resolvedProbeDir,
            kernelPath: resolvedArtifacts.kernelPath,
            natKernelPath: resolvedArtifacts.natKernelPath,
            artifactsDir: resolvedArtifacts.artifactsDir,
            gwImageDir: resolvedGwImageDir,
            homeDir: NSHomeDirectory()
        )
        guard let nodePlistData = nodePlist.data(using: .utf8) else {
            throw ValidationError("failed to encode node plist")
        }
        fm.createFile(atPath: paths.nodePlistPath, contents: nodePlistData)

        // 9-10. (Removed in ADR-0022) netd bootstrap + XPC subnet fetch are eliminated.
        // pod-host integration means run-node owns the vmnet network in-process, so the order is:
        // generate PKI/kubeconfig here → bootstrap run-node → run-node creates the network with the same subnet
        // → start CP with the already-generated PKI.
        // The subnet used for PKI is the assigned value (descriptor.subnet) directly.
        // After run-node starts, read-back verification ensures the assigned and actual subnets match (KanataCommand).

        // 11. Generate PKI — apiserverIP/etcdIP are .2/.3 of the assigned subnet
        let assignedSubnetPrefix = descriptor.subnet.split(separator: ".").prefix(3).joined(separator: ".")
        let apiserverIP = "\(assignedSubnetPrefix).2"
        let etcdIP = "\(assignedSubnetPrefix).3"
        try PKIBootstrapper.ensurePKI(
            pkiDir: paths.pkiDir,
            apiserverIP: apiserverIP,
            etcdIP: etcdIP,
            logger: logger
        )

        // 12. Generate admin.kubeconfig (server is 127.0.0.1:<per-cluster proxy port>)
        try AdminKubeconfig.generate(
            pkiDir: paths.pkiDir,
            outPath: paths.adminKubeconfigPath,
            clusterName: paths.kubeClusterName,
            contextName: paths.contextName,
            userName: paths.kubeUserName,
            serverPort: descriptor.apiserverProxyPort,
            logger: logger
        )

        // 12b. Generate controller-manager.conf / scheduler.conf (server is the actual apiserverIP).
        // cm/scheduler connect directly to apiserver inside the VM, so the real IP is used instead of 127.0.0.1.
        try AdminKubeconfig.generateComponentKubeconfig(
            pkiDir: paths.pkiDir,
            apiserverIP: apiserverIP,
            outPath: (paths.pkiDir as NSString).appendingPathComponent("controller-manager.conf"),
            clusterName: paths.kubeClusterName,
            contextName: "system:kube-controller-manager",
            userName: "system:kube-controller-manager",
            certName: "controller-manager",
            logger: logger
        )
        try AdminKubeconfig.generateComponentKubeconfig(
            pkiDir: paths.pkiDir,
            apiserverIP: apiserverIP,
            outPath: (paths.pkiDir as NSString).appendingPathComponent("scheduler.conf"),
            clusterName: paths.kubeClusterName,
            contextName: "system:kube-scheduler",
            userName: "system:kube-scheduler",
            certName: "scheduler",
            logger: logger
        )

        // 13. Non-destructive merge into ~/.kube/config
        let userKubeconfig = "\(NSHomeDirectory())/.kube/config"
        try KubeconfigMerger.mergeNonDestructive(
            adminKubeconfigPath: paths.adminKubeconfigPath,
            into: userKubeconfig,
            logger: logger
        )

        // 14. (Removed in ADR-0022) descriptor.subnet stays as the assigned value.
        // run-node's read-back verification guarantees that the actual and assigned subnets match,
        // so overwriting subnet here is unnecessary (a consequence of removing XPC fetch).

        // 15. Bootstrap the node (in-process pod-host; no netd job exists)
        try LaunchdManager.bootstrapNode(paths: paths, userID: getuid())

        // 16. Wait for the control plane (legacy fire-and-forget if --no-wait)
        if wait {
            let exitCode = await waitForControlPlane(
                adminKubeconfigPath: paths.adminKubeconfigPath,
                nodeName: nodeName,
                clusterName: name,
                clusterDNS: descriptor.clusterDNS,
                timeoutSeconds: timeout,
                nodeLabel: paths.nodeLabel,
                userID: getuid(),
                kubeletPort: resolvedKubeletPort,
                logger: logger
            )
            if exitCode != 0 {
                // Leave status as .creating (do not call registry.update)
                throw ExitCode(exitCode)
            }
        }

        // 17. Update status to .running
        descriptor.status = .running
        try await registry.update(descriptor)

        // 18. Success message
        print("Cluster '\(name)' created. Try: kubectl --context kanata-\(name) get nodes")
    }
}

// MARK: - Control plane wait helper

/// Internal type representing the result of crash-loop monitoring.
private enum CrashLoopResult: Sendable {
    /// Normal: no crash-loop was detected (exited due to timeout or Task cancellation).
    case notDetected
    /// Crash-loop detected. Holds the last observed exit code.
    case detected(lastExitCode: Int)
}

/// Builds a client from admin.kubeconfig and runs ControlPlaneReadiness.
/// Returns 0 on success, 1 on timeout or failure.
///
/// When a crash-loop is detected, cancels the ControlPlaneReadiness wait early,
/// prints a clear error message, and returns 1.
///
/// - Parameters:
///   - adminKubeconfigPath: Path to the admin kubeconfig.
///   - nodeName: Node name of the control-plane VM.
///   - clusterName: Cluster name (used in error messages).
///   - timeoutSeconds: Total wait timeout in seconds.
///   - nodeLabel: launchd job label for the node (e.g. `io.kanata.kanata.dev`).
///   - userID: Current user UID. Used for launchctl queries.
///   - kubeletPort: Finalized kubelet port (used in error messages).
///   - logger: Logger.
private func waitForControlPlane(
    adminKubeconfigPath: String,
    nodeName: String,
    clusterName: String,
    clusterDNS: String,
    timeoutSeconds: Int,
    nodeLabel: String,
    userID: uid_t,
    kubeletPort: Int,
    logger: Logger
) async -> Int32 {
    // Build a RawRestClient from admin.kubeconfig.
    // TLS/authentication is resolved by SwiftkubeClient's KubeConfig loader.
    let rawClient: any RawRestClient
    do {
        let kubeConfig = try KubeConfig.from(url: URL(fileURLWithPath: adminKubeconfigPath))
        guard let kubeClient = KubernetesClient(kubeConfig: kubeConfig, contextName: nil) else {
            logger.error("waitForControlPlane: KubernetesClient init failed")
            print("Error: could not load admin kubeconfig — check \(adminKubeconfigPath)")
            return 1
        }
        rawClient = try KubernetesRawRestClient(
            config: kubeClient.config,
            logger: Logger(label: "kanata.cp-wait")
        )
        // kubeClient shutdown not needed: KubernetesRawRestClient owns its own HTTPClient.
        try? kubeClient.syncShutdown()
    } catch {
        logger.error("waitForControlPlane: failed to build client", metadata: ["error": .string("\(error)")])
        print("Error: failed to load admin kubeconfig: \(error)")
        return 1
    }

    let waiter = ControlPlaneReadiness(
        client: rawClient,
        nodeName: nodeName,
        clusterDNS: clusterDNS,
        timeout: .seconds(timeoutSeconds),
        logger: Logger(label: "kanata.cp-readiness")
    )

    print("Waiting for control plane (timeout: \(timeoutSeconds)s)...")

    // Run ControlPlaneReadiness.wait and crash-loop monitoring concurrently.
    // ControlPlaneReadiness checks Task.isCancelled, so when the monitoring task
    // detects a crash-loop, it can cancel the Task for early exit.
    let (result, crashLoopResult) = await withTaskGroup(
        of: (ReadinessResult?, CrashLoopResult?).self
    ) { group in

        // Task 1: ControlPlaneReadiness.wait
        group.addTask {
            let readiness = await waiter.wait { progress in
                switch progress {
                case .apiserverWaiting(let attempt):
                    // Only print once every 5 attempts (to avoid excessive output)
                    if attempt == 1 || attempt % 5 == 0 {
                        print("  Waiting for apiserver... (attempt \(attempt))")
                    }
                case .apiserverReady:
                    print("  ✓ apiserver /readyz ok")
                case .componentReady(let component):
                    print("  ✓ \(component)")
                case .progress(let ready, let total):
                    _ = (ready, total)  // Currently omitted because componentReady handles individual display
                case .serviceAccountWaiting(let attempt):
                    if attempt == 1 || attempt % 5 == 0 {
                        print("  Waiting for default ServiceAccount... (attempt \(attempt))")
                    }
                case .defaultServiceAccountReady:
                    print("  ✓ default ServiceAccount ready")
                case .kubeDNSServiceReady:
                    print("  ✓ kube-dns Service ready")
                }
            }
            return (readiness, nil)
        }

        // Task 2: crash-loop monitoring.
        // If consecutive hasFailed observations reach the threshold, it is deemed a crash-loop.
        // Right after startup the pid may not exist yet / there is lag before the first crash,
        // so polling begins after a minimum initial grace period of 3 seconds.
        group.addTask {
            let crashLoopThreshold = 3  // consecutive hasFailed count to declare a crash-loop
            let pollIntervalNs: UInt64 = 3_000_000_000  // poll every 3 seconds
            let initialDelayNs: UInt64 = 3_000_000_000  // 3-second initial grace period after startup

            // Initial grace period: wait for launchd to bring up the job
            try? await Task.sleep(nanoseconds: initialDelayNs)

            var consecutiveFailures = 0
            var lastObservedExitCode: Int = 0

            while !Task.isCancelled {
                if let status = LaunchdJobStatus.query(label: nodeLabel, userID: userID) {
                    if status.hasFailed {
                        consecutiveFailures += 1
                        lastObservedExitCode = status.lastExitCode ?? 0
                        logger.debug(
                            "waitForControlPlane: node job hasFailed",
                            metadata: [
                                "consecutiveFailures": .string("\(consecutiveFailures)"),
                                "lastExitCode": .string("\(lastObservedExitCode)"),
                            ]
                        )
                        if consecutiveFailures >= crashLoopThreshold {
                            // crash-loop confirmed → no ReadinessResult needed, return nil
                            return (nil, .detected(lastExitCode: lastObservedExitCode))
                        }
                    } else {
                        // Starting or running normally → reset counter
                        consecutiveFailures = 0
                    }
                }
                // If the job is not yet registered (nil), treat it as "still registering" and continue waiting

                try? await Task.sleep(nanoseconds: pollIntervalNs)
            }
            return (nil, .notDetected)
        }

        // When either task returns a result first, cancel the other and exit.
        var readinessResult: ReadinessResult?
        var crashResult: CrashLoopResult = .notDetected

        // Receive the first task to complete
        if let first = await group.next() {
            if let readinessValue = first.0 {
                // ControlPlaneReadiness completed first → cancel the monitoring task
                readinessResult = readinessValue
                group.cancelAll()
            } else if let crashValue = first.1 {
                // Monitoring task returned a result first
                crashResult = crashValue
                group.cancelAll()
                // Wait for ControlPlaneReadiness task cleanup (resource release)
                _ = await group.next()
            }
        }

        // When a crash-loop is detected, ReadinessResult remains nil
        return (readinessResult, crashResult)
    }

    // Crash-loop detected: print a clear error and exit early
    if case .detected(let exitCode) = crashLoopResult {
        print("Error: node process is crash-looping (last exit code = \(exitCode)) — control plane cannot start.")
        print("  This usually means the kubelet port :\(kubeletPort) is already in use (e.g. a legacy `io.kanata.kanata` singleton).")
        print("  See: docs/user/troubleshooting.md")
        print("  Logs: /tmp/kanata-\(clusterName).log")
        print("  Cluster '\(clusterName)' left in 'creating' state for inspection.")
        return 1
    }

    guard let result else {
        // Normally the ControlPlaneReadiness result should never be nil, but guard just in case
        print("Error: control plane wait was interrupted unexpectedly.")
        return 1
    }

    if result.success {
        return 0
    }

    // Timeout/failure: print details and exit with a non-zero code
    let readyNames = result.components.filter(\.isReady).map(\.component.rawValue)
    let notReadyNames = result.notReady.map(\.rawValue)

    print("Error: control plane did not become ready within \(timeoutSeconds)s.")
    if !readyNames.isEmpty {
        print("  Ready:     \(readyNames.joined(separator: ", "))")
    }
    print("  Not ready: \(notReadyNames.joined(separator: ", "))")
    print("  Logs: /tmp/kanata-\(clusterName).log")
    print("  Cluster '\(clusterName)' left in 'creating' state for inspection.")
    return 1
}
