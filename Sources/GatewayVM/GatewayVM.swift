// GatewayVM — actor managing the gateway VM
//
// Responsibilities:
//   - Start the gateway pseudo-pod using the NAT kernel (.artifacts/nat-kernel/vmlinux).
//   - Delegate lifetime management to kanata-pod-shim (D1 = shim management). The shim
//     survives a kanata kill -9; after kanata restarts it reconnects to the existing shim
//     via PodRuntimeImpl.recoverPods.
//   - Apply nft rulesets and DNS zones to the gw container via the shim's Exec RPC.
//
// G1a confirmed: LinuxContainer does not isolate the network namespace (the namespaces list
//   in LinuxContainer.swift:416 does not include .network). All containers share the VM's
//   root netns. → nft/sysctl commands run via Exec RPC act directly on the VM root netns.
//
// Gateway pseudo-pod configuration:
//   uid: "kanata-gateway" (PodRuntimeImpl.gatewayUID)
//   containers: ["gw" (kanata/gateway:latest)]
//   kernelPathOverride: natKernelPath (.artifacts/nat-kernel/vmlinux)
//   podIP: podSubnet .1 (fixed)
//   restartPolicy: .always (T4 survivability after kanata kill -9)
//
// CoreDNS has been moved to a CP static pod (podSubnet.4) per ADR-0016.
//   applyDNSZone → atomically writes <runDir>/coredns/cluster.hosts via Foundation
//   virtiofs propagates this to /etc/coredns inside the CoreDNS static pod VM
//   CoreDNS hosts plugin reload (5s) auto-detects mtime changes and applies them.
//
// nft drive path: GatewayVM → (Exec RPC) → kanata-gateway shim → gw container → VM root netns
//   The gw container image includes sh/nft, so exec is available.
//
// See: docs/adr/0005-gateway-vm-networking.md, docs/adr/0011-gateway-vm-netns-and-control-protocol.md
//      docs/adr/0016-coredns-static-pod.md

import Containerization
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import KanataShimAPI
import Logging
import NIOCore
import PodRuntime

// MARK: - GatewayControl protocol

/// Control-plane API implemented by GatewayVM.
/// Used by ProxyReconciler and DNS components (G2 and later).
public protocol GatewayControl: Sendable {
    /// Ensures the gateway VM is running. Starts it if not already running; no-op if already up.
    /// Also called on the recover path after a kanata restart.
    func ensureRunning() async throws

    /// Atomically replaces the entire nft ruleset.
    /// `ruleset` is a string in `nft -f -` format (the atomic, self-contained form produced by ProxyReconciler).
    func applyNftRuleset(_ ruleset: String) async throws

    /// Applies DNS zone configuration to the CoreDNS hosts file.
    /// `zoneData` is in hosts-file format (lines of "IP FQDN").
    func applyDNSZone(_ zoneData: String) async throws

    /// Declaratively and idempotently assigns LoadBalancer VIPs to the gateway VM's NIC.
    /// No-op if `vips` matches the currently assigned set.
    /// Additions use `ip addr add <VIP>/32 dev eth0`; removals use `ip addr del <VIP>/32 dev eth0`.
    func applyVirtualIPs(_ vips: [String]) async throws
}

// MARK: - NoopGatewayControl

/// No-op implementation of GatewayControl. Used as a fallback when there are zero gateways.
public struct NoopGatewayControl: GatewayControl, Sendable {
    public init() {}
    public func ensureRunning() async throws {}
    public func applyNftRuleset(_ ruleset: String) async throws {}
    public func applyDNSZone(_ zoneData: String) async throws {}
    public func applyVirtualIPs(_ vips: [String]) async throws {}
}

// MARK: - GatewayVMError

public enum GatewayVMError: Error, CustomStringConvertible {
    case bootFailed(String)
    case execFailed(command: String, exitCode: Int32, stderr: String)
    case notRunning

    public var description: String {
        switch self {
        case .bootFailed(let reason):
            return "GatewayVM boot failed: \(reason)"
        case .execFailed(let cmd, let code, let stderr):
            return "GatewayVM exec '\(cmd)' failed (exit=\(code)): \(stderr.prefix(200))"
        case .notRunning:
            return "GatewayVM is not running"
        }
    }
}

// MARK: - GatewayVM actor

@available(macOS 26.0, *)
public actor GatewayVM: GatewayControl {

    // MARK: Configuration

    private let natKernelPath: String
    private let podSubnet: String  // e.g. "192.168.210.0"
    /// Gateway VM UID for this node. ADR-0023 D-5: "kanata-gateway-<nodeName>".
    /// For single-node backward compatibility, pass PodRuntimeImpl.gatewayUID ("kanata-gateway").
    private let nodeUID: String
    /// Gateway VM IP for this node (podSubnet .5/.6/.7…).
    /// ADR-0023 D-3: nodeIndex=0→.5, 1→.6, 2→.7. The caller computes this via ClusterPaths.gatewayIP.
    private let gatewayIP: String  // e.g. "192.168.210.5"
    private let podRuntime: PodRuntimeImpl
    /// Directory where PodRuntimeImpl stores shim metadata.
    /// Allows file-based shim liveness checks even if ensureRunning is called before recoverPods.
    private let runDir: String
    /// Host-side path to the CoreDNS static pod configuration directory.
    /// Must match the virtiofs hostPath in the CoreDNS Pod so cluster.hosts writes are propagated.
    /// When overridden with --cp-dns-config-dir, KanataCommand injects the non-default value (ADR-0016).
    private let coreDNSConfigDir: String
    /// ImageStore path (.artifacts/images). Used for local import of the gw image.
    private let imagesDir: String
    /// gw-image OCI Layout directory (read-only bundled asset).
    /// When empty, falls back to `<imagesDir>/../gw-image` for backward compatibility.
    private let gwImageDir: String
    private let logger: Logger

    // MARK: Runtime state

    /// Set of VIPs currently assigned to the gateway VM's NIC.
    /// Retained by applyVirtualIPs for diff-based application. Actor isolation guarantees exclusive access.
    private var appliedVIPs: Set<String> = []

    // MARK: Constants

    private static let gwContainerID = "gw"

    /// NIC name, matching the "eth0" used in the send_redirects disable loop in setupGateway.
    /// The gateway VM starts with a single NIC connected to vmnet, and the sysctl iface loop
    /// explicitly names "eth0", so this is also fixed here.
    private static let gwNICName = "eth0"

    /// gw container image reference (G8: alpine-based image with nft baked in).
    /// Makefile target build-gw-image exports this as an OCI Layout to .artifacts/gw-image/.
    /// ensureRunning imports it into ImageStore via store.load().
    /// The reference name must match the --tag used in the Dockerfile.
    private static let gwImage = "docker.io/kanata/gateway:latest"

    /// gw container startup command.
    /// nft/iproute2/netcat-openbsd are baked into the image; no apk add needed.
    private static let gwCommand: [String] = ["sleep", "infinity"]

    /// Maximum retry count when waiting for nft to become available (2s × 5 = 10s).
    /// Since nft is baked into the image, a short safety margin is sufficient.
    private static let nftReadyMaxRetries = 5

    /// OCI Layout directory name for the gw image (<artifactsDir>/<gwImageOCIDirName>).
    /// The Makefile build-gw-image target outputs to this directory.
    private static let gwImageOCIDirName = "gw-image"

    // MARK: - init

    /// - Parameters:
    ///   - natKernelPath: Path to the NAT kernel binary (.artifacts/nat-kernel/vmlinux).
    ///   - podSubnet: VM network CIDR base (e.g. "192.168.210.0").
    ///   - nodeUID: Gateway VM UID for this node. ADR-0023 D-5: "kanata-gateway-<nodeName>".
    ///     When omitted, uses the single-node backward-compatible value PodRuntimeImpl.gatewayUID ("kanata-gateway").
    ///   - gatewayIP: Gateway VM IP for this node. Pass the value computed by ClusterPaths.gatewayIP
    ///     per ADR-0023 D-3 (nodeIndex=0→.5, 1→.6, …). When omitted, derives .5 from podSubnet.
    ///   - podRuntime: PodRuntimeImpl instance responsible for Pod startup and shim management.
    ///   - runDir: Directory for runtime files such as shim sockets.
    ///   - coreDNSConfigDir: Directory for CoreDNS hosts file writes. Defaults to runDir/coredns when empty.
    ///   - imagesDir: ImageStore directory (.artifacts/images).
    ///   - gwImageDir: gw-image OCI Layout directory. Defaults to <imagesDir>/../gw-image when empty.
    ///   - logger: Logger.
    public init(
        natKernelPath: String,
        podSubnet: String,
        nodeUID: String = PodRuntimeImpl.gatewayUID,
        gatewayIP: String = "",
        podRuntime: PodRuntimeImpl,
        runDir: String = "\(NSHomeDirectory())/.kanata/run",
        coreDNSConfigDir: String = "",
        imagesDir: String = "\(NSHomeDirectory())/.kanata/.artifacts/images",
        gwImageDir: String = "",
        logger: Logger
    ) {
        self.natKernelPath = natKernelPath
        self.podSubnet = podSubnet
        self.nodeUID = nodeUID
        self.podRuntime = podRuntime
        self.runDir = runDir
        // When coreDNSConfigDir is empty, build the default (<runDir>/coredns) after runDir is set.
        // When overridden with --cp-dns-config-dir, use that value as-is.
        self.coreDNSConfigDir = coreDNSConfigDir.isEmpty ? "\(runDir)/coredns" : coreDNSConfigDir
        self.imagesDir = imagesDir
        self.gwImageDir = gwImageDir

        // When gatewayIP is not specified, derive .5 from podSubnet (backward compatibility).
        // For multi-node use, always pass the value computed by ClusterPaths.gatewayIP explicitly.
        // .1=host bridge, .2=apiserver, .3=etcd, .4=coreDNS, .5=gateway VM (nodeIndex=0)
        if !gatewayIP.isEmpty {
            self.gatewayIP = gatewayIP
        } else {
            let parts = podSubnet.components(separatedBy: ".")
            self.gatewayIP = parts.count == 4 ? "\(parts[0]).\(parts[1]).\(parts[2]).5" : "192.168.210.5"
        }

        self.logger = logger
    }

    // MARK: - GatewayControl

    public func ensureRunning() async throws {
        // If the NAT kernel does not exist, skip gateway startup.
        // ClusterIP and DNS will not be available, but Pods continue to run.
        guard FileManager.default.fileExists(atPath: natKernelPath) else {
            logger.warning(
                "GatewayVM: NAT kernel not found, skipping gateway boot",
                metadata: ["path": .string(natKernelPath)])
            return
        }

        // Path 1: recoverPods completed first — an entry is already in runningShims.
        // registerGatewayUID is idempotent, so calling it before or after recover is safe.
        await podRuntime.registerGatewayUID(nodeUID)
        if let socketPath = await podRuntime.gatewaySocketPath(uid: nodeUID) {
            logger.debug(
                "GatewayVM: gateway shim already running (via recoverPods)",
                metadata: ["uid": .string(nodeUID), "socket": .string(socketPath)])
            return
        }

        logger.info(
            "GatewayVM: starting gateway shim-pod",
            metadata: ["uid": .string(nodeUID), "ip": .string(gatewayIP), "kernel": .string(natKernelPath)])

        // Import the gw image into ImageStore from the local OCI Layout.
        // This ensures shim's CreatePod hits store.get() and does not need a network pull.
        // If the OCI Layout directory is absent, log a warning and continue (the shim will attempt a pull).
        // Use gwImageDir if resolved (brew/dev path), otherwise derive <imagesDir>/../gw-image for backward compatibility.
        let gwOCIDir = gwImageDir.isEmpty ? "\(imagesDir)/../\(Self.gwImageOCIDirName)" : gwImageDir
        let gwOCIURL = URL(fileURLWithPath: gwOCIDir).standardized
        if FileManager.default.fileExists(atPath: gwOCIURL.path) {
            do {
                let store = try ImageStore(path: URL(fileURLWithPath: imagesDir))
                let loaded = try await store.load(from: gwOCIURL)
                logger.info(
                    "GatewayVM: gw image loaded from local OCI layout",
                    metadata: ["ref": .string(loaded.first?.reference ?? "?"), "dir": .string(gwOCIURL.path)])
            } catch {
                logger.warning(
                    "GatewayVM: failed to load gw image from OCI layout, shim will pull",
                    metadata: ["error": .string(error.localizedDescription)])
            }
        } else {
            logger.warning(
                "GatewayVM: gw OCI layout not found, shim will pull from registry",
                metadata: ["dir": .string(gwOCIURL.path)])
        }

        // Reserve the .1 IP from the pool before calling startPod.
        await podRuntime.reserveGatewayIP(gatewayIP)

        // CoreDNS has been moved to a CP static pod (podSubnet.4) per ADR-0016.
        // Simple Pod spec containing only the gw container (nft).
        // uid/name use nodeUID (= "kanata-gateway-<nodeName>") to avoid collisions across N nodes.
        let pod = PodSpec(
            uid: nodeUID,
            namespace: "kube-system",
            name: nodeUID,
            containers: [
                ContainerSpec(
                    name: Self.gwContainerID,
                    image: Self.gwImage,
                    command: Self.gwCommand
                )
            ],
            volumes: [],
            cpus: 1,
            memoryBytes: 256 * 1024 * 1024,
            podIP: gatewayIP,
            restartPolicy: .always,
            dnsPolicy: .none,
            dnsConfig: .empty,
            kernelPathOverride: natKernelPath
        )

        // N-4: Pass NodeNetworkContext. The gateway pod boots in-process with isGatewayPod=true and
        // uses actualGateway (.1), so the gatewayIP value does not affect routing.
        let nodeContext = NodeNetworkContext(gatewayIP: gatewayIP, gatewayUID: nodeUID)
        _ = try await podRuntime.startPod(pod: pod, nodeContext: nodeContext)
        logger.info("GatewayVM: gateway shim-pod started")

        // Initial setup: ip_forward / send_redirects.
        // CoreDNS starts autonomously from the virtiofs-mounted Corefile, so no exec is needed.
        try await setupGateway()
    }

    public func applyNftRuleset(_ ruleset: String) async throws {
        guard let socketPath = await podRuntime.gatewaySocketPath(uid: nodeUID) else {
            throw GatewayVMError.notRunning
        }
        logger.info("GatewayVM: applying nft ruleset")
        // Pipe the atomic, self-contained ruleset generated by ProxyReconciler directly to nft -f -.
        let result = try await execInGW(
            socketPath: socketPath,
            args: ["sh", "-c", "printf '%s' \(shellQuote(ruleset)) | /usr/sbin/nft -f -"]
        )
        if result.exitCode != 0 {
            logger.error(
                "GatewayVM: nft -f failed",
                metadata: ["exit": "\(result.exitCode)", "stderr": .string(result.stderr.prefix(300).description)])
            throw GatewayVMError.execFailed(
                command: "nft -f -",
                exitCode: result.exitCode,
                stderr: result.stderr
            )
        }
        logger.info("GatewayVM: nft ruleset applied")
    }

    public func applyDNSZone(_ zoneData: String) async throws {
        // CoreDNS is distroless, so exec is not available. Atomically rewrite the host-side file via Foundation.
        // virtiofs propagates it to /etc/coredns/cluster.hosts inside the CoreDNS static pod VM.
        // The CoreDNS hosts plugin reload (5s) auto-detects the mtime change and applies the update.
        // The write destination is coreDNSConfigDir, finalized at init time (ADR-0016).
        // When overridden with --cp-dns-config-dir, KanataCommand injects the value, keeping both sides consistent.
        let hostsPath = "\(coreDNSConfigDir)/cluster.hosts"

        logger.info("GatewayVM: applying DNS zone (host-side write)", metadata: ["len": "\(zoneData.count)"])

        guard let data = zoneData.data(using: .utf8) else {
            throw GatewayVMError.bootFailed("applyDNSZone: zoneData is not valid UTF-8")
        }
        do {
            // Data.write(options:.atomic) internally performs tmp→rename, allowing overwrite of existing files.
            // FileManager.moveItem throws when the destination exists, so it is not used.
            try data.write(to: URL(fileURLWithPath: hostsPath), options: .atomic)
        } catch {
            // Do not fall back to a direct write when the atomic write fails (avoids a partial-write state).
            logger.warning(
                "GatewayVM: failed to write CoreDNS hosts file",
                metadata: ["error": .string(error.localizedDescription)])
            throw error
        }

        let recordCount = zoneData.isEmpty ? 0 : zoneData.components(separatedBy: "\n").filter { !$0.isEmpty }.count
        logger.info("GatewayVM: CoreDNS hosts file updated", metadata: ["records": "\(recordCount)"])
    }

    public func applyVirtualIPs(_ vips: [String]) async throws {
        // Only the nodeIndex=0 gateway VM aggregates and holds VIPs (prevents L2 ARP conflicts).
        // The nft DNAT fan-out is configured on all gateways by a separate component.
        guard let socketPath = await podRuntime.gatewaySocketPath(uid: nodeUID) else {
            throw GatewayVMError.notRunning
        }

        let desired = Set(vips)

        // No-op when the set is unchanged — same idempotency-skip philosophy as applyNftRuleset.
        guard desired != appliedVIPs else {
            logger.debug("GatewayVM: VIPs unchanged, skipping apply", metadata: ["count": "\(desired.count)"])
            return
        }

        let toAdd = desired.subtracting(appliedVIPs)
        let toRemove = appliedVIPs.subtracting(desired)

        logger.info(
            "GatewayVM: applying VIP diff",
            metadata: ["add": "\(toAdd.count)", "del": "\(toRemove.count)", "nic": .string(Self.gwNICName)])

        // Remove first to avoid assigning duplicate IPs.
        for vip in toRemove.sorted() {
            logger.debug("GatewayVM: removing VIP", metadata: ["vip": .string(vip)])
            let result = try await execInGW(
                socketPath: socketPath,
                args: ["ip", "addr", "del", "\(vip)/32", "dev", Self.gwNICName]
            )
            if result.exitCode != 0 {
                // EADDRNOTAVAIL (address not assigned) is effectively a no-op; log as warning only.
                // Other errors are thrown to the caller.
                logger.warning(
                    "GatewayVM: ip addr del failed",
                    metadata: [
                        "vip": .string(vip), "exit": "\(result.exitCode)",
                        "stderr": .string(result.stderr.prefix(200).description),
                    ])
                throw GatewayVMError.execFailed(
                    command: "ip addr del \(vip)/32 dev \(Self.gwNICName)",
                    exitCode: result.exitCode,
                    stderr: result.stderr
                )
            }
        }

        // Add new VIPs.
        for vip in toAdd.sorted() {
            logger.debug("GatewayVM: adding VIP", metadata: ["vip": .string(vip)])
            let result = try await execInGW(
                socketPath: socketPath,
                args: ["ip", "addr", "add", "\(vip)/32", "dev", Self.gwNICName]
            )
            if result.exitCode != 0 {
                logger.error(
                    "GatewayVM: ip addr add failed",
                    metadata: [
                        "vip": .string(vip), "exit": "\(result.exitCode)",
                        "stderr": .string(result.stderr.prefix(200).description),
                    ])
                throw GatewayVMError.execFailed(
                    command: "ip addr add \(vip)/32 dev \(Self.gwNICName)",
                    exitCode: result.exitCode,
                    stderr: result.stderr
                )
            }
        }

        // Update internal state for diff computation on the next call.
        appliedVIPs = desired
        logger.info(
            "GatewayVM: VIPs applied",
            metadata: ["active": "\(appliedVIPs.count)", "nic": .string(Self.gwNICName)])
    }

    // MARK: - Private: initial setup

    /// Configures ip_forward and send_redirects immediately after the gateway shim starts.
    ///
    /// The gw container (nft baked-in image) has tools available almost immediately after startup, but
    /// as a precaution, retries until "nft list ruleset" succeeds for up to 10s (2s × 5).
    /// CoreDNS was moved to a CP static pod per ADR-0016, so no :53 readiness wait is needed.
    private func setupGateway() async throws {
        guard let socketPath = await podRuntime.gatewaySocketPath(uid: nodeUID) else {
            throw GatewayVMError.notRunning
        }

        // Retry until nft is available to confirm tooling is ready.
        logger.info("GatewayVM: waiting for gw container tools")
        var toolsReady = false
        for attempt in 0..<Self.nftReadyMaxRetries {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            let result = try? await execInGW(socketPath: socketPath, args: ["nft", "list", "ruleset"])
            if result?.exitCode == 0 {
                toolsReady = true
                logger.info(
                    "GatewayVM: gw container tools ready",
                    metadata: ["attempt": "\(attempt + 1)"])
                break
            }
        }
        guard toolsReady else {
            throw GatewayVMError.bootFailed("gw container tools (nft) not ready after \(Self.nftReadyMaxRetries * 2)s")
        }

        // Enable ip_forward.
        logger.info("GatewayVM: enabling ip_forward")
        let ipfResult = try await execInGW(
            socketPath: socketPath,
            args: ["sysctl", "-w", "net.ipv4.ip_forward=1"]
        )
        guard ipfResult.exitCode == 0 else {
            throw GatewayVMError.execFailed(
                command: "sysctl ip_forward=1",
                exitCode: ipfResult.exitCode,
                stderr: ipfResult.stderr
            )
        }
        logger.info("GatewayVM: ip_forward enabled")

        // Disable ICMP redirects (IPv4).
        for iface in ["all", "default", "eth0"] {
            _ = try? await execInGW(
                socketPath: socketPath,
                args: ["sysctl", "-w", "net.ipv4.conf.\(iface).send_redirects=0"]
            )
        }

        // Enable IPv6 forwarding.
        // Required for ULA Pod → gateway VM → vmnet NAT66 → host GUA egress path.
        logger.info("GatewayVM: enabling IPv6 forwarding")
        let ipv6fResult = try await execInGW(
            socketPath: socketPath,
            args: ["sysctl", "-w", "net.ipv6.conf.all.forwarding=1"]
        )
        guard ipv6fResult.exitCode == 0 else {
            throw GatewayVMError.execFailed(
                command: "sysctl net.ipv6.conf.all.forwarding=1",
                exitCode: ipv6fResult.exitCode,
                stderr: ipv6fResult.stderr
            )
        }
        logger.info("GatewayVM: IPv6 forwarding enabled")

        // Suppress ICMPv6 redirects to avoid confusing Pod routing tables.
        // IPv6 has no send_redirects knob; accept_redirects=0 prevents the gateway
        // from acting on redirects it receives (defence-in-depth; best-effort).
        for iface in ["all", "default", "eth0"] {
            _ = try? await execInGW(
                socketPath: socketPath,
                args: ["sysctl", "-w", "net.ipv6.conf.\(iface).accept_redirects=0"]
            )
        }
    }

    // MARK: - Private: Exec RPC helpers

    struct ExecResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    /// Sends an Exec RPC to the gw container (netshoot). Used for nft/sysctl/ip commands.
    private func execInGW(socketPath: String, args: [String]) async throws -> ExecResult {
        try await execViaShim(socketPath: socketPath, containerID: Self.gwContainerID, args: args)
    }

    /// Invokes the shim's Exec RPC (bidi streaming), runs the command, and returns the exit code and output.
    private func execViaShim(socketPath: String, containerID: String, args: [String]) async throws -> ExecResult {
        // M23 CP convergence fix: route loopback exec onto PodRuntime's dedicated loopback ELG
        // to avoid monopolizing the singleton ELG (when running in-process).
        let elg = await podRuntime.loopbackEventLoopGroup()
        return try await withGRPCClient(
            transport: .http2NIOPosix(
                target: .unixDomainSocket(path: socketPath),
                transportSecurity: .plaintext,
                eventLoopGroup: elg
            )
        ) { grpcClient in
            let client = PodShim.Client(wrapping: grpcClient)

            let setupMsg: ShimV1_ExecClientMessage = {
                var setup = ShimV1_ExecSetup()
                setup.containerID = containerID
                setup.processID = UUID().uuidString
                setup.command = args
                setup.env = ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"]
                setup.tty = false
                var msg = ShimV1_ExecClientMessage()
                msg.setup = setup
                return msg
            }()
            let closeMsg: ShimV1_ExecClientMessage = {
                var msg = ShimV1_ExecClientMessage()
                msg.stdinClose = true
                return msg
            }()

            let req = GRPCCore.StreamingClientRequest(of: ShimV1_ExecClientMessage.self) { writer in
                try await writer.write(setupMsg)
                try await writer.write(closeMsg)
            }

            return try await client.exec(request: req) { response in
                var stdoutData = Data()
                var stderrData = Data()
                var exitCode: Int32 = -1

                for try await msg in response.messages {
                    switch msg.payload {
                    case .stdoutChunk(let data):
                        stdoutData.append(data)
                    case .stderrChunk(let data):
                        stderrData.append(data)
                    case .exitCode(let code):
                        exitCode = code
                    case .none:
                        break
                    }
                }

                return ExecResult(
                    exitCode: exitCode,
                    stdout: String(data: stdoutData, encoding: .utf8) ?? "",
                    stderr: String(data: stderrData, encoding: .utf8) ?? ""
                )
            }
        }
    }

    // MARK: - Private: utilities

    private func shellQuote(_ str: String) -> String {
        "'" + str.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
