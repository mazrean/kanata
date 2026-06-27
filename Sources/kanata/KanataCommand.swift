import ArgumentParser
import ClusterManager
import ControlPlane
import Foundation
import GatewayVM
import KanataCore
import KubeletServer
import Logging
import NodeController
import PodController
import PodRuntime
import StaticPodSource
import StorageController
import SwiftkubeClient
import SwiftkubeModel

// MARK: - KubernetesClient adapter for MirrorPodClient

/// Adapter that allows KubernetesClient to be used as a MirrorPodClient.
/// Used for POST/DELETE of static pod mirror pods.
extension KubernetesClient: MirrorPodClient {
    public func createPod(namespace: String, _ pod: core.v1.Pod) async throws -> core.v1.Pod {
        try await namespaceScoped(for: core.v1.Pod.self).create(inNamespace: .namespace(namespace), pod)
    }

    public func deletePod(namespace: String, name: String) async throws {
        do {
            try await namespaceScoped(for: core.v1.Pod.self).delete(
                inNamespace: .namespace(namespace),
                name: name,
                options: meta.v1.DeleteOptions(gracePeriodSeconds: 0)
            )
        } catch let error as SwiftkubeClientError {
            // Ignore 404 (mirror pod may already be deleted)
            if case .statusError(let status) = error, status.code == 404 { return }
            throw error
        }
    }
}

// MARK: - Root command group

@main
struct Kanata: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "kanata",
        abstract: "macOS Kubernetes node agent — runs Pods as lightweight Linux VMs.",
        version: KanataVersion.current,
        subcommands: [
            Create.self,
            Delete.self,
            Get.self,
            Kubeconfig.self,
            RunNode.self,
        ]
    )
}

// MARK: - Intermediate command groups (ADR §C-1)

struct Create: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "create",
        abstract: "Create kanata resources.",
        subcommands: [CreateCluster.self]
    )
}

struct Delete: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "delete",
        abstract: "Delete kanata resources.",
        subcommands: [DeleteCluster.self]
    )
}

struct Get: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "get",
        abstract: "Display kanata resources.",
        subcommands: [GetClusters.self]
    )
}

// MARK: - RunNode (internal subcommand; plist invokes `kanata run-node --cluster <name>`)

struct RunNode: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run-node",
        abstract: "Run the kanata node agent (internal — invoked by launchd).",
        // Marked as internal; hidden from `kanata --help` (ADR §C-6)
        shouldDisplay: false
    )

    // Sentinel constant for self-host detection: defines the default value of `--kubeconfig` in one place.
    // The self-host check is a literal comparison `kubeconfig == RunNode.defaultKubeconfigPath`,
    // so if this default changes, the detection logic must change with it.
    static let defaultKubeconfigPath: String = "\(NSHomeDirectory())/.kube/config"

    // MARK: - Cluster-aware flag (ADR §C-6, §G-1)

    /// Per-cluster name. Required because this is an internal command launched by launchd.
    @Option(help: "Cluster name (required when launched by launchd).")
    var cluster: String

    // MARK: - Existing flags (all preserved as-is for backward compatibility)

    @Option(help: "Path to the Linux kernel image.")
    var kernelPath: String = ".artifacts/kernel/vmlinux"

    @Option(help: "Node name to register with the cluster.")
    var nodeName: String = ProcessInfo.processInfo.hostName

    @Option(help: "Path to kubeconfig file.")
    var kubeconfig: String = RunNode.defaultKubeconfigPath

    @Option(help: "kubelet HTTPS port.")
    var kubeletPort: Int = 10250

    @Option(help: "Kubernetes context name (empty = current context).")
    var kubeContext: String = ""

    @Option(help: "Directory for OCI image cache and rootfs images.")
    var artifactsDir: String = ".artifacts"

    @Option(help: "Directory containing the kanata-probe binary (default: auto-detect brew/dev layout).")
    var probeBinDir: String = ""

    @Option(help: "Directory containing the gw-image OCI layout (default: auto-detect brew/dev layout).")
    var gwImageDir: String = ""

    // Default is ~/.kanata/run (writable without root). After M8 launchd integration, this will change to /var/run/kanata.
    @Option(help: "Run directory for shim sockets and PID files (default: ~/.kanata/run).")
    var runDir: String = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.kanata/run"

    @Option(help: "vmnet subnet base address for Pod IPs (e.g. 192.168.200.0).")
    var podSubnet: String = "192.168.200.0"

    @Option(help: "Path to the NAT-enabled kernel image for the gateway VM (default: .artifacts/nat-kernel/vmlinux).")
    var natKernelPath: String = ".artifacts/nat-kernel/vmlinux"

    /// Authorization mode.
    ///   none    = all endpoints unauthenticated (default; regression guard)
    ///   enforce = validates Bearer token via the Kubernetes TokenReview API (m9-compatible)
    ///   rbac    = enforce + SubjectAccessReview (also returns 403)
    @Option(help: "Authentication mode: none (default), enforce (TokenReview), or rbac (TokenReview + SubjectAccessReview).")
    var authMode: String = "none"

    /// CSR mode.
    ///   off = use a self-signed certificate (default; regression guard)
    ///   on  = obtain a CA-signed certificate via the Kubernetes kubelet-serving CSR
    @Option(help: "CSR mode: off (default, self-signed) or on (kubelet-serving CSR).")
    var csrMode: String = "off"

    /// Bootstrap mode.
    ///   off = use admin kubeconfig (default; regression guard)
    ///   on  = submit a client CSR with a bootstrap token, acquire a node client cert,
    ///         and use the system:node:<nodeName> identity for all subsequent apiserver access
    @Option(help: "Bootstrap mode: off (default, admin kubeconfig) or on (client CSR bootstrap for node identity).")
    var bootstrapMode: String = "off"

    /// Bootstrap token (required when bootstrap-mode=on).
    /// A string in <id>.<secret> format issued by `kubeadm token create --ttl=0`.
    @Option(help: "Bootstrap token for client CSR (required when bootstrap-mode=on).")
    var bootstrapToken: String = ""

    /// Static pod manifest directory. If not specified, the static pod feature is disabled.
    /// Manifests generated by the CP bootstrap script are placed here.
    @Option(help: "Directory to watch for static pod manifests (disabled if not set).")
    var staticPodPath: String = ""

    /// Whether to automatically materialize embedded CP static pods.
    ///   on  (default) = materialize embedded templates into --cp-manifest-dir and read from there.
    ///   off           = do not materialize embedded manifests (also applies when --static-pod-path is specified separately).
    @Option(help: "Control plane embedded manifest mode: on (default, materialize embedded CP manifests) or off.")
    var controlPlane: String = "on"

    /// Directory where embedded CP manifests are materialized (used only when controlPlane=on).
    @Option(help: "Directory where embedded CP manifests are materialized (default: ~/.kanata/static-pods).")
    var cpManifestDir: String = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.kanata/static-pods"

    /// PKI directory referenced by CP components (certificates and kubeconfig).
    @Option(help: "PKI directory for CP components (certs/kubeconfig, default: ~/.kanata/pki).")
    var cpPkiDir: String = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.kanata/pki"

    /// Pod IP for kube-apiserver. If empty, the .2 address of podSubnet is used.
    @Option(help: "kube-apiserver Pod IP (default: podSubnet .2, e.g. 192.168.200.2).")
    var cpApiserverIP: String = ""

    /// Pod IP for etcd. If empty, the .3 address of podSubnet is used.
    @Option(help: "etcd Pod IP (default: podSubnet .3, e.g. 192.168.200.3).")
    var cpEtcdIP: String = ""

    /// Image version for the embedded kube-apiserver/controller-manager/scheduler.
    @Option(help: "Kubernetes version tag for CP component images (default: v1.36.0).")
    var cpK8sVersion: String = "v1.36.0"

    /// Image version for the embedded etcd.
    @Option(help: "etcd image version for CP (default: 3.5.16-0).")
    var cpEtcdVersion: String = "3.5.16-0"

    /// Fixed IP for the CoreDNS Pod. If empty, the .4 address of podSubnet is used.
    @Option(help: "CoreDNS Pod IP (default: podSubnet .4, e.g. 192.168.200.4).")
    var cpDnsIP: String = ""

    /// Host-side directory for CoreDNS config files.
    @Option(help: "Host directory for CoreDNS config files (Corefile, cluster.hosts). Default: <runDir>/coredns.")
    var cpDnsConfigDir: String = ""

    /// Image version for the embedded CoreDNS.
    @Option(help: "CoreDNS image version for CP (default: 1.12.1).")
    var cpCoreDNSVersion: String = "1.12.1"

    /// Image version for the metrics-server Deployment (deployed as part of the CP bootstrap).
    @Option(help: "metrics-server image version (default: v0.7.2).")
    var cpMetricsServerVersion: String = "v0.7.2"

    // MARK: - Default-value sentinels — used for cluster-driven overriding detection

    // Each flag's default value is stored as a constant. When the user explicitly provides a value
    // (i.e., it differs from the default), the CLI flag takes precedence over ClusterDescriptor
    // (ADR §G-1 backward compatibility).
    private static let defaultRunDir: String =
        "\(FileManager.default.homeDirectoryForCurrentUser.path)/.kanata/run"
    private static let defaultCpPkiDir: String =
        "\(FileManager.default.homeDirectoryForCurrentUser.path)/.kanata/pki"
    private static let defaultCpManifestDir: String =
        "\(FileManager.default.homeDirectoryForCurrentUser.path)/.kanata/static-pods"
    private static let defaultCpDnsConfigDir: String = ""
    private static let defaultPodSubnet: String = "192.168.200.0"
    private static let defaultKubeletPort: Int = 10250

    mutating func run() async throws {
        // MARK: - Cluster-driven overriding (ADR §C-6, §G-1, §G-4)
        //
        // When --cluster is specified:
        //   Load ClusterPaths + ClusterDescriptor and overwrite each flag's default value.
        //   Flags explicitly provided by the user (≠ default value) are preserved for backward compatibility.
        //
        // When --cluster is empty:
        //   External cluster join mode. Follows the exact same path as today's Kanata.run() (ADR §G-1).

        // Paths used for per-cluster PKI/kubeconfig generation.
        // ClusterPaths validation + path derivation
        let paths = try ClusterPaths(name: cluster)
        // Load ClusterDescriptor (produce a clear error if it does not exist)
        guard let desc = try await ClusterRegistry().get(name: cluster) else {
            throw ValidationError(
                "cluster '\(cluster)' not found — run `kanata create cluster \(cluster)` first"
            )
        }

        // Overwrite with per-cluster values where the flag is still at its default (explicit values are preserved)
        if runDir == RunNode.defaultRunDir { runDir = paths.runDir }
        if cpPkiDir == RunNode.defaultCpPkiDir { cpPkiDir = paths.pkiDir }
        if cpManifestDir == RunNode.defaultCpManifestDir { cpManifestDir = paths.staticPodsDir }
        if cpDnsConfigDir == RunNode.defaultCpDnsConfigDir { cpDnsConfigDir = paths.coreDNSConfigDir }
        if podSubnet == RunNode.defaultPodSubnet { podSubnet = desc.subnet }
        if kubeletPort == RunNode.defaultKubeletPort { kubeletPort = desc.kubeletPort }

        // Per-cluster admin kubeconfig / kubeconfig name (ADR §E-2)
        let effectiveAdminKubeconfigPath = paths.adminKubeconfigPath
        let effectiveContextName = paths.contextName
        let effectiveKubeClusterName = paths.kubeClusterName
        let effectiveKubeUserName = paths.kubeUserName

        // Ensure run-dir exists for all code paths: launchd, manual, and e2e (don't rely on e2e scripts' mkdir).
        try? FileManager.default.createDirectory(atPath: runDir, withIntermediateDirectories: true)

        // Ensure storage dirs exist idempotently so the etcd hostPath virtiofs share has a real
        // host directory even for clusters created before M26 (which did not mkdir storage at create time).
        try? FileManager.default.createDirectory(atPath: paths.storageDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: paths.etcdDataDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: "\(paths.storageDir)/pv", withIntermediateDirectories: true)

        bootstrapLogging()
        let logger = Logger(label: "kanata")
        logger.info("kanata \(KanataVersion.current) starting", metadata: ["node": .string(nodeName)])

        // ADR-0022 (M23 Stage C): --cluster is required. Always self-host mode (ADR §G-4).
        let isSelfHostMode = true

        // M20: In self-host mode, generate PKI/kubeconfig before KubeConfig.from(...) and
        // switch the kubeconfig path kanata reads to admin.kubeconfig.
        // If --kubeconfig is explicitly specified, skip this block (regression guard).
        let effectiveKubeconfigPath: String
        if isSelfHostMode {
            // Derive apiserverIP / etcdIP (same logic as the CP materialize block; no duplication).
            // podSubnet is pre-netd-alignment but PKI/kubeconfig generation only needs the IPs, so this is fine.
            // If cpApiserverIP/cpEtcdIP are explicitly set, those take precedence (preserving existing behavior).
            let subnetParts = podSubnet.components(separatedBy: ".")
            let subnetPrefix = subnetParts.count == 4
                ? "\(subnetParts[0]).\(subnetParts[1]).\(subnetParts[2])"
                : "192.168.200"
            let apiserverIP = cpApiserverIP.isEmpty ? "\(subnetPrefix).2" : cpApiserverIP
            let etcdIP = cpEtcdIP.isEmpty ? "\(subnetPrefix).3" : cpEtcdIP

            logger.info(
                "kanata: self-host mode — auto-generating PKI/kubeconfig",
                metadata: ["apiserverIP": .string(apiserverIP), "etcdIP": .string(etcdIP)]
            )

            // PKI generation failure is fatal → log the error then throw to terminate the process.
            // Without PKI/admin kubeconfig, neither the CP nor kanata's own connection can be established,
            // so we exit immediately rather than falling back, to prevent an inconsistent state.
            do {
                try PKIBootstrapper.ensurePKI(
                    pkiDir: cpPkiDir,
                    apiserverIP: apiserverIP,
                    etcdIP: etcdIP,
                    logger: logger
                )
                logger.info("kanata: PKI generation complete", metadata: ["pkiDir": .string(cpPkiDir)])

                try AdminKubeconfig.generate(
                    pkiDir: cpPkiDir,
                    outPath: effectiveAdminKubeconfigPath,
                    clusterName: effectiveKubeClusterName,
                    contextName: effectiveContextName,
                    userName: effectiveKubeUserName,
                    serverPort: desc.apiserverProxyPort,
                    logger: logger
                )
                logger.info(
                    "kanata: admin kubeconfig generation complete",
                    metadata: ["path": .string(effectiveAdminKubeconfigPath)]
                )

                try KubeconfigMerger.mergeNonDestructive(
                    adminKubeconfigPath: effectiveAdminKubeconfigPath,
                    into: RunNode.defaultKubeconfigPath,
                    logger: logger
                )
                logger.info(
                    "kanata: kubeconfig non-destructive merge complete",
                    metadata: ["merged_into": .string(RunNode.defaultKubeconfigPath)]
                )
            } catch {
                logger.error(
                    "kanata: self-host PKI/kubeconfig generation failed — aborting startup",
                    metadata: ["error": .string("\(error)")]
                )
                throw error
            }

            // Switch the kubeconfig kanata uses for its own connection to admin.kubeconfig.
            // `self.kubeconfig` is not modified; effectiveKubeconfigPath is managed as a local variable.
            effectiveKubeconfigPath = effectiveAdminKubeconfigPath
            logger.info(
                "kanata: self-host mode — switching kubeconfig to admin.kubeconfig",
                metadata: ["path": .string(effectiveKubeconfigPath)]
            )
        } else {
            // External cluster join mode: --kubeconfig explicitly specified or controlPlane=off. No generation.
            effectiveKubeconfigPath = kubeconfig
        }

        // Hold kubeConfig in a variable to extract cluster CA bytes (for M11 mTLS DI).
        let kubeConfig = try KubeConfig.from(url: URL(fileURLWithPath: effectiveKubeconfigPath))
        guard let kubeClient = KubernetesClient(
            kubeConfig: kubeConfig,
            contextName: kubeContext.isEmpty ? nil : kubeContext
        ) else {
            logger.error("KubernetesClient init failed")
            throw ExitCode(1)
        }
        defer { try? kubeClient.syncShutdown() }

        // M11 mTLS: extract the cluster CA from kubeconfig.
        // kubeClient.config.trustRoots (NIOSSLTrustRoots) is parsed internally by SwiftkubeClient,
        // but passing NIOSSLTrustRoots to KubeletServer would require a direct NIOSSL import.
        // Instead, pass it as PEM bytes and let KubeletServer parse them internally.
        // Extraction order: context → cluster → certificate-authority-data.
        let clusterCAPEMBytes: [UInt8]? = {
            let targetContext = kubeContext.isEmpty ? kubeConfig.currentContext : kubeContext
            guard let ctx = kubeConfig.contexts?.first(where: { $0.name == targetContext })?.context,
                  let cluster = kubeConfig.clusters?.first(where: { $0.name == ctx.cluster })?.cluster
            else {
                logger.warning("M11 mTLS: could not resolve cluster from kubeconfig context")
                return nil
            }
            if let caData = cluster.certificateAuthorityData {
                logger.info("M11 mTLS: cluster CA from certificate-authority-data (\(caData.count) bytes)")
                return [UInt8](caData)
            }
            logger.warning("M11 mTLS: cluster has no certificate-authority-data, mTLS peer cert will be nil")
            return nil
        }()

        // M12 node identity: when bootstrap-mode=on, submit a client CSR with the bootstrap token,
        // wait for automatic approval by csrapprover, and acquire a node client cert.
        // Rebuild RawRestClient with the obtained x509 cert and pass it to all subsequent components.
        // bootstrap-mode=off (default) keeps the admin kubeconfig in place (regression guard).
        let rawRestClient: any RawRestClient
        if bootstrapMode == "on" {
            guard !bootstrapToken.isEmpty else {
                logger.error("kanata: bootstrap-mode=on requires --bootstrap-token")
                throw ExitCode(1)
            }
            logger.info("kanata: bootstrap-mode=on, starting client CSR bootstrap...")
            let (nodeCert, nodeKey) = try await clientCSRBootstrap(
                bootstrapToken: bootstrapToken,
                nodeName: nodeName,
                baseConfig: kubeClient.config,
                runDir: runDir,
                logger: Logger(label: "kanata.bootstrap")
            )
            // Build an x509 RawRestClient from the node client cert (MTELG enforced)
            // Create a new config that replaces the admin kubeconfig's authentication with x509
            let nodeConfig = KubernetesClientConfig(
                masterURL: kubeClient.config.masterURL,
                namespace: kubeClient.config.namespace,
                authentication: .x509(clientCertificate: nodeCert, clientKey: nodeKey),
                trustRoots: kubeClient.config.trustRoots,
                insecureSkipTLSVerify: kubeClient.config.insecureSkipTLSVerify,
                timeout: kubeClient.config.timeout,
                redirectConfiguration: kubeClient.config.redirectConfiguration
            )
            rawRestClient = try KubernetesRawRestClient(config: nodeConfig, logger: logger)
            logger.info(
                "kanata: bootstrap-mode=on, node client cert acquired",
                metadata: ["node": .string(nodeName)]
            )
        } else {
            // off = use admin kubeconfig as-is (compatible with M1–M11, regression guard)
            rawRestClient = try KubernetesRawRestClient(
                config: kubeClient.config,
                logger: logger
            )
            logger.info("kanata: bootstrap-mode=off, using admin kubeconfig")
        }

        // Build PodRuntime before PKI/CP startup so that the vmnet network is created early
        // and its read-back value can be compared against the assigned subnet (ADR-0022 §subnet/PKI rewiring).
        // The same PodRuntimeImpl instance is reused downstream, keeping network reservations at exactly one.
        let resolvedKanataBin = try ExecutableResolver.resolveKanata(argv0: CommandLine.arguments[0])
        let resolvedProbeDirEarly = try ProbePathResolver.resolve(
            explicit: probeBinDir,
            kanataBinaryPath: resolvedKanataBin,
            baseDir: FileManager.default.currentDirectoryPath
        )
        let podRuntime = PodRuntimeImpl(
            kernelPath: kernelPath,
            artifactsDir: artifactsDir,
            probeBinDir: resolvedProbeDirEarly,
            runDir: runDir,
            podSubnet: podSubnet,
            vmnetSubnet: podSubnet,
            logger: Logger(label: "kanata.runtime")
        )

        // Subnet alignment / read-back verification (ADR-0022):
        // Compare the read-back subnet of the vmnet network owned by run-node against the assigned subnet.
        // If they differ, certificate IPs would be mismatched, so we fail fast (silent inconsistency is forbidden).
        guard let actualSubnet = await podRuntime.actualSubnet() else {
            logger.error(
                "kanata: vmnet network creation failed — aborting startup. Root cause is a throw in VmnetNetworkOwner.create (see the preceding \"PodRuntime: vmnet network create failed\" log line for which vmnet API failed and its status_raw). Check: macOS 26 / vm.entitlements signing / vmnet reservation exhaustion."
            )
            // vmnet network creation failed: the network was never established, so no release is needed.
            // throw ExitCode is converted to Darwin.exit, which does not guarantee ARC deinit.
            // However, since the network is not established, calling stopAllPods is unnecessary.
            throw ExitCode(1)
        }
        if actualSubnet != podSubnet {
            // Read-back and assigned subnet mismatch. PKI was generated with the assigned subnet,
            // so certificate IPs would be wrong. Fail fast instead of continuing silently
            // (ADR-0022: this lets us detect when the hint==actual invariant breaks).
            logger.error(
                "kanata: vmnet read-back subnet does not match assigned subnet — aborting because PKI certificate IPs would be mismatched",
                metadata: [
                    "assigned": .string(podSubnet),
                    "actual": .string(actualSubnet),
                ]
            )
            // The vmnet network was created (actualSubnet is non-nil), so it must be released (CFRelease).
            // throw ExitCode is converted to Darwin.exit, which does not guarantee ARC deinit.
            // stopAllPods(gracePeriodSeconds: 0) is the only safe path to release the vmnet network.
            await podRuntime.stopAllPods(gracePeriodSeconds: 0)
            logger.info("kanata: early-exit — vmnet network released (subnet mismatch)")
            throw ExitCode(1)
        }
        logger.info(
            "kanata: vmnet read-back subnet matches assigned subnet (pod-host)",
            metadata: ["subnet": .string(actualSubnet)]
        )

        // Z: start the host TCP proxy — after podSubnet is finalized, derive apiserverIP (.2) and
        // asynchronously start a raw TCP proxy from 127.0.0.1:6443 → apiserverIP:6443.
        // This is meaningful only when controlPlane=on (self-host), but is harmless in off mode, so it always starts.
        // Bind failures are handled in APIServerProxy.run() with a warning only (non-fatal).
        if isSelfHostMode {
            let capturedPodRuntime = podRuntime
            let proxy = APIServerProxy(
                execRunner: podRuntime,
                findApiserverPodUID: {
                    await capturedPodRuntime.findPodUID(containerName: "kube-apiserver")
                },
                listenPort: Int32(desc.apiserverProxyPort),
                logger: Logger(label: "kanata.apiproxy")
            )
            Task {
                await proxy.run()
            }
            logger.info("kanata: APIServerProxy started (exec-based tunnel)")
        }

        // M16 CP embedding: after podSubnet is finalized (netd aligned), materialize CP manifests
        // before StaticPodSource is initialized. IP derivation uses the finalized podSubnet, hence this position.
        // If --static-pod-path is explicitly specified, that directory takes priority and embedded materialization
        // is skipped (M13 e2e regression guard: do not overwrite the directory created by cp-bootstrap.sh).
        // M18 CoreDNS: dnsIP and dnsConfigDir are derived after podSubnet is finalized and must also be
        // passed to GatewayVM construction (applyDNSZone destination) and ProxyReconciler (ServiceProxyController),
        // so they are computed here, outside the controlPlane block.
        let subnetPartsForDNS = podSubnet.components(separatedBy: ".")
        let subnetPrefixForDNS = subnetPartsForDNS.count == 4
            ? "\(subnetPartsForDNS[0]).\(subnetPartsForDNS[1]).\(subnetPartsForDNS[2])"
            : "192.168.200"
        let coreDNSIP = cpDnsIP.isEmpty ? "\(subnetPrefixForDNS).4" : cpDnsIP
        let coreDNSConfigDir = cpDnsConfigDir.isEmpty ? "\(runDir)/coredns" : cpDnsConfigDir

        let effectiveStaticPodPath: String?
        if !staticPodPath.isEmpty {
            // Use the explicitly specified path as-is
            effectiveStaticPodPath = staticPodPath
            logger.info("kanata: static-pod-path explicitly specified — skipping embedded CP materialization",
                        metadata: ["path": .string(staticPodPath)])
        } else if controlPlane == "on" {
            // Derive .2/.3 from the first 3 octets of podSubnet.
            // Example: "192.168.200.0" → apiserver "192.168.200.2", etcd "192.168.200.3"
            let subnetParts = podSubnet.components(separatedBy: ".")
            let subnetPrefix = subnetParts.count == 4
                ? "\(subnetParts[0]).\(subnetParts[1]).\(subnetParts[2])"
                : "192.168.200"
            let apiserverIP = cpApiserverIP.isEmpty ? "\(subnetPrefix).2" : cpApiserverIP
            let etcdIP = cpEtcdIP.isEmpty ? "\(subnetPrefix).3" : cpEtcdIP
            do {
                // Prepare the CoreDNS config dir (Corefile + cluster.hosts) before materialization.
                // virtiofs mounts the directory snapshot at startPod time, so it must be ready before static pods start.
                try prepareCoreDNSConfigDir(
                    at: coreDNSConfigDir,
                    clusterDNS: desc.clusterDNS,
                    podSubnet: podSubnet,
                    serviceSubnet: desc.serviceCIDR,
                    logger: logger
                )

                _ = try ControlPlaneStaticPods.materialize(
                    into: cpManifestDir,
                    parameters: .init(
                        apiserverIP: apiserverIP,
                        etcdIP: etcdIP,
                        pkiDir: cpPkiDir,
                        k8sVersion: cpK8sVersion,
                        etcdVersion: cpEtcdVersion,
                        etcdDataDir: paths.etcdDataDir,
                        coreDNSIP: coreDNSIP,
                        coreDNSConfigDir: coreDNSConfigDir,
                        coreDNSVersion: cpCoreDNSVersion
                    ),
                    logger: logger
                )
                logger.info(
                    "CP embedded manifests materialized to \(cpManifestDir) (apiserver=\(apiserverIP) etcd=\(etcdIP) dns=\(coreDNSIP))"
                )
                effectiveStaticPodPath = cpManifestDir
            } catch {
                logger.error("kanata: CP manifest materialization failed — disabling static pods and continuing",
                             metadata: ["error": .string("\(error)")])
                effectiveStaticPodPath = nil
            }
        } else {
            // controlPlane == "off" and --static-pod-path not specified → static pods disabled
            effectiveStaticPodPath = nil
            logger.info("kanata: controlPlane=off and static-pod-path not specified — static pods disabled")
        }

        // MARK: - Shared services: auth reviewers (common to all nodes)

        // F2/F5: Create authentication/authorization reviewers based on auth-mode.
        //   none    → both reviewer and accessReviewer are nil (all unauthenticated; regression guard)
        //   enforce → TokenReviewer only (checks authenticated)
        //   rbac    → TokenReviewer + SubjectAccessReviewer (401 + 403)
        let tokenReviewer: (any TokenReviewer)?
        let accessReviewer: (any AccessReviewer)?
        switch authMode {
        case "enforce":
            tokenReviewer = KubeTokenReviewer(
                rawRestClient: rawRestClient,
                logger: Logger(label: "kanata.tokenreviewer")
            )
            accessReviewer = nil
            logger.info("kanata: auth-mode=enforce, TokenReview API enabled")
        case "rbac":
            tokenReviewer = KubeTokenReviewer(
                rawRestClient: rawRestClient,
                logger: Logger(label: "kanata.tokenreviewer")
            )
            accessReviewer = KubeSubjectAccessReviewer(
                rawRestClient: rawRestClient,
                logger: Logger(label: "kanata.accessreviewer")
            )
            logger.info("kanata: auth-mode=rbac, TokenReview + SubjectAccessReview enabled")
        default:
            tokenReviewer = nil
            accessReviewer = nil
            logger.info("kanata: auth-mode=none, authentication disabled")
        }

        // MARK: - Shared services: finalize the full node name list before GwImageDir resolution (for N-9 SAN)

        // Full list of node names to include in SANs. Used for both csrMode=on and self-signed.
        // desc.nodes is available after ClusterDescriptor is loaded, so this is computed here.
        let allNodeNames: [String] = desc.nodes.map { $0.name }

        // MARK: - Shared services: CSRs are generated per-node (N-9)

        // F3/F4: When csr-mode=on, create a CSRManager for each node and bootstrap it.
        // off (default): all nodes have servingCertHolder = nil → self-signed path (regression guard).
        //
        // Reason for per-node separation: each KubeletServer listens on a different port,
        // so the server certificate's SAN must include at least the node's own name.
        // If multiple nodes share a single cert, list the other node names in additionalDNSNames.
        //
        // Bootstrap runs serially for all nodes (approval wait is at most 60s × node count).
        // Parallelization is possible in the future, but v1 keeps it simple with serial execution.
        struct PerNodeCSR {
            let holder: ServingCertHolder
            let manager: CSRManager
        }
        var perNodeCSRMap: [String: PerNodeCSR] = [:]  // nodeName → CSR

        if csrMode == "on" {
            logger.info("kanata: csr-mode=on, bootstrapping CSR per-node...")
            let ip = primaryIPv4Address() ?? "127.0.0.1"
            // Include other node names in SANs as well (same policy as N-12: enumerate all node names in SAN)
            let additionalDNSNames = allNodeNames

            for nodeDesc in desc.nodes {
                let nodeTag = nodeDesc.name
                logger.info("kanata: CSR bootstrap for node",
                            metadata: ["node": .string(nodeTag)])
                let holder = try CSRManager.makeHolder(ip: ip, additionalDNSNames: additionalDNSNames)
                let mgr = CSRManager(
                    nodeName: nodeDesc.name,
                    rawRestClient: rawRestClient,
                    holder: holder,
                    runDir: runDir,
                    additionalDNSNames: additionalDNSNames,
                    logger: Logger(label: "kanata.csrmanager.\(nodeTag)")
                )
                try await mgr.bootstrap()
                logger.info("kanata: CSR bootstrap complete",
                            metadata: ["node": .string(nodeTag)])
                perNodeCSRMap[nodeDesc.name] = PerNodeCSR(holder: holder, manager: mgr)
            }
        } else {
            logger.info("kanata: csr-mode=off, self-signed TLS")
        }

        // MARK: - Shared services: GwImageDir resolution (common to all nodes)

        // Resolve the gw-image OCI Layout. If the plist passes an absolute path via --gw-image-dir, use it;
        // if empty (e.g., direct invocation), auto-detect from the brew/dev layout.
        // Even if not found, the gateway can fall back to registry pull, so we do not fail fast.
        let resolvedGwImageDir = (try? GwImagePathResolver.resolve(
            explicit: gwImageDir,
            kanataBinaryPath: resolvedKanataBin,
            baseDir: FileManager.default.currentDirectoryPath
        )) ?? ""

        // MARK: - Per-node stack construction (ADR-0023 D-4)
        //
        // Iterate over desc.nodes and create the NodeController / PodController / KubeletServer / GatewayVM
        // for each node. When desc.nodes has exactly one entry (host node only), behavior is identical
        // to the existing implementation.

        /// Groups all components for a single node.
        struct PerNodeStack {
            let nodeDescriptor: NodeDescriptor
            let nodeController: NodeController
            let podController: PodController
            let kubeletServer: KubeletServer
            let gatewayVM: GatewayVM
            let staticPodSource: (any StaticPodEventSource)?
        }

        var perNodeStacks: [PerNodeStack] = []

        // Synchronously reserve all gateway IPs for all nodes before pod IP allocation (prevents IP conflicts).
        // By registering in allocatedIPs before allocateIP scans 6...254,
        // we avoid a race between the deferred Task in GatewayVM.ensureRunning() and dynamic IP allocation for static pods.
        for nodeDesc in desc.nodes {
            await podRuntime.reserveGatewayIP(nodeDesc.gatewayIP)
        }

        // Apply the control-plane taint only when workers exist (kind-compatible behavior).
        // In a single-node (CP-only) cluster, remove the taint so that normal pods can be
        // scheduled onto the CP node (root fix for the e2e T6 single-node egress regression).
        let hasWorker = desc.nodes.contains { $0.role == .worker }

        for nodeDesc in desc.nodes {
            let nodeTag = nodeDesc.name  // log identifier

            // Build a KanataConfig specific to this node.
            // staticPodPath is assigned only to the host node (control-plane).
            // Worker nodes do not have static pods (ADR-0023 D-1).
            let nodeStaticPodPath: String? = nodeDesc.role == .controlPlane ? effectiveStaticPodPath : nil
            let nodeKanataConfig = KanataConfig(
                nodeName: nodeDesc.name,
                kubeconfigPath: effectiveKubeconfigPath,
                // N-8: Used to advertise NodeController's daemonEndpoints.kubeletEndpoint.Port.
                // The actual bind of KubeletServer is handled by KubeletServerConfig.port (below),
                // so KanataConfig.kubeletPort is passed as an advertisement-only value per node (N-9 compliant).
                kubeletPort: nodeDesc.kubeletPort,
                staticPodPath: nodeStaticPodPath
            )

            let nc = NodeController(
                config: nodeKanataConfig,
                nodeClient: kubeClient,
                leaseClient: kubeClient,
                rawRestClient: rawRestClient,
                // NodeController internally attaches config.nodeName to Logger metadata (N-8).
                logger: Logger(label: "kanata.nodecontroller"),
                isControlPlane: nodeDesc.role == .controlPlane,
                applyControlPlaneTaint: nodeDesc.role == .controlPlane && hasWorker
            )

            // podRuntime was already built upstream (in the read-back verification block) and is shared here.

            // Compute the first host address of serviceCIDR as the kubernetes master Service ClusterIP.
            // Example: "10.96.0.0/12" → network base 10.96.0.0 + 1 = "10.96.0.1"
            // (PKIBootstrapper also hardcodes the same value "10.96.0.1" in the apiserver SAN, so they match.)
            let kubernetesServiceHost: String = {
                let cidr = desc.serviceCIDR  // e.g. "10.96.0.0/12"
                let parts = cidr.split(separator: "/", maxSplits: 1)
                guard parts.count == 2,
                      let prefixLen = Int(parts[1]), prefixLen >= 0, prefixLen <= 32
                else { return "10.96.0.1" }

                let ipStr = String(parts[0])
                let octets = ipStr.split(separator: ".").compactMap { UInt32($0) }
                guard octets.count == 4 else { return "10.96.0.1" }

                let raw = (octets[0] << 24) | (octets[1] << 16) | (octets[2] << 8) | octets[3]
                // Network address mask calculation (mask=0 when prefixLen=0)
                let mask: UInt32 = prefixLen == 0 ? 0 : (~UInt32(0)) << (32 - prefixLen)
                let networkBase = raw & mask
                let firstHost = networkBase + 1

                let o0 = (firstHost >> 24) & 0xFF
                let o1 = (firstHost >> 16) & 0xFF
                let o2 = (firstHost >> 8)  & 0xFF
                let o3 =  firstHost        & 0xFF
                return "\(o0).\(o1).\(o2).\(o3)"
            }()

            let resolver = Resolver(
                configMapClient: kubeClient,
                secretClient: kubeClient,
                pvcClient: kubeClient,
                pvClient: kubeClient,
                runDir: runDir,
                nodeName: nodeDesc.name,
                logger: Logger(label: "kanata.resolver.\(nodeTag)"),
                kubernetesServiceHost: kubernetesServiceHost
            )

            // The static pod source is created only for the host node (control-plane).
            // effectiveStaticPodPath is determined by the CP materialize block above.
            let nodeSps: (any StaticPodEventSource)?
            if let spPath = nodeKanataConfig.staticPodPath {
                logger.info("kanata: static pod path set",
                            metadata: ["node": .string(nodeTag), "path": .string(spPath)])
                nodeSps = StaticPodSource(
                    manifestDir: spPath,
                    nodeName: nodeDesc.name,
                    mirrorClient: kubeClient,
                    logger: Logger(label: "kanata.staticpodsource.\(nodeTag)")
                )
            } else {
                nodeSps = nil
                logger.info("kanata: static pod path not set — static pod feature disabled",
                            metadata: ["node": .string(nodeTag)])
            }

            // N-7 + N-5: Compute gatewayUID once and pass the same value to both
            // PodController (nodeContext) and GatewayVM (nodeUID) (single-source contract).
            // serviceCIDR is threaded so PodController can inject the ClusterIP route into CP
            // static pods whose default gateway is the host bridge (.1) rather than the gateway VM.
            let gatewayUID = "kanata-gateway-\(nodeDesc.name)"
            let pcNodeContext = NodeNetworkContext(
                gatewayIP: nodeDesc.gatewayIP,
                gatewayUID: gatewayUID,
                serviceCIDR: desc.serviceCIDR,
                nodeName: nodeDesc.name
            )
            let pc = PodController(
                config: nodeKanataConfig,
                podClient: kubeClient,
                eventClient: kubeClient,
                rawRestClient: rawRestClient,
                podRuntime: podRuntime,
                resolver: resolver,
                nodeNetworkContext: pcNodeContext,
                execRunner: podRuntime,
                restarter: podRuntime,
                staticPodSource: nodeSps,
                mirrorPodClient: kubeClient,
                logger: Logger(label: "kanata.podcontroller.\(nodeTag)")
            )

            // N-9: Have each KubeletServer listen on a different port per node.
            // KubeletServer binds to KubeletServerConfig.port, so passing nodeDesc.kubeletPort
            // is sufficient to have N instances listening on separate ports.
            // The serving cert uses the per-node CSR holder (when csr-mode=on).
            // When csr-mode=off, a self-signed cert is generated with all node names in the SAN (same policy as N-12).
            let nodeServingCertHolder: ServingCertHolder?
            if csrMode == "on" {
                nodeServingCertHolder = perNodeCSRMap[nodeDesc.name]?.holder
            } else {
                // Self-signed: pass all node names to additionalDNSNames to unify the SAN.
                // generateSelfSignedCert inside KubeletServer.start() will use this.
                // However, KubeletServer calls generateSelfSignedCert internally when certHolder=nil,
                // so we do not pass a holder here (nil = self-signed path; regression guard).
                nodeServingCertHolder = nil
            }
            let nodeKubeletServerConfig = KubeletServerConfig(
                port: nodeDesc.kubeletPort,
                additionalDNSNames: allNodeNames
            )
            let ks = KubeletServer(
                config: nodeKubeletServerConfig,
                logger: Logger(label: "kanata.kubeletserver.\(nodeTag)"),
                podLogIndex: pc,
                logsBaseDir: runDir,
                execRunner: podRuntime,
                portForwardIndex: podRuntime,
                portForwardRunner: podRuntime,
                metricsProvider: podRuntime,
                tokenReviewer: tokenReviewer,
                accessReviewer: accessReviewer,
                nodeName: nodeDesc.name,
                servingCertHolder: nodeServingCertHolder,
                // M11 mTLS: inject the cluster CA from kubeconfig (as PEM bytes) into KubeletServer.
                clusterCAPEMBytes: clusterCAPEMBytes
            )

            // N-5: Pass the per-node gatewayUID and gatewayIP to GatewayVM.
            // Use the single-source gatewayUID computed above to keep it consistent with PodController.
            let gvm = GatewayVM(
                natKernelPath: natKernelPath,
                podSubnet: podSubnet,
                nodeUID: gatewayUID,
                gatewayIP: nodeDesc.gatewayIP,
                podRuntime: podRuntime,
                runDir: runDir,
                coreDNSConfigDir: coreDNSConfigDir,
                imagesDir: "\(artifactsDir)/images",
                gwImageDir: resolvedGwImageDir,
                logger: Logger(label: "kanata.gateway.\(nodeTag)")
            )

            perNodeStacks.append(
                PerNodeStack(
                    nodeDescriptor: nodeDesc,
                    nodeController: nc,
                    podController: pc,
                    kubeletServer: ks,
                    gatewayVM: gvm,
                    staticPodSource: nodeSps
                )
            )

            logger.info("kanata: per-node stack built",
                        metadata: [
                            "node": .string(nodeDesc.name),
                            "role": .string(nodeDesc.role.rawValue),
                            "kubeletPort": .string("\(nodeDesc.kubeletPort)"),
                            "gatewayIP": .string(nodeDesc.gatewayIP),
                        ])
        }

        // MARK: - Start gateway VMs + ServiceProxyController in the background
        //
        // N-6: Pass all nodes' GatewayVMs to a single ServiceProxyController to fan out (ADR-0023 §150).
        // - Gateway boot runs as an independent background Task per node; does not block Node registration/Ready.
        // - ServiceProxyController starts without waiting for boot completion and begins the informer watch.
        //   Applies to gateways that are not yet ready naturally absorb errors each reconcile cycle.
        // - clusterDNS is retrieved from ClusterDescriptor (shared value finalized in N-1).
        let capturedCoreDNSIP = coreDNSIP
        let capturedClusterDNS = desc.clusterDNS
        let allGatewayVMs: [GatewayVM] = perNodeStacks.map { $0.gatewayVM }
        let capturedLogger = logger

        // Boot each node's GatewayVM as an independent background Task.
        for stack in perNodeStacks {
            let capturedGatewayVM = stack.gatewayVM
            let capturedNodeTag = stack.nodeDescriptor.name
            Task {
                do {
                    try await capturedGatewayVM.ensureRunning()
                    capturedLogger.info("kanata: gateway VM ready",
                                        metadata: ["node": .string(capturedNodeTag)])
                } catch {
                    capturedLogger.error(
                        "kanata: gateway VM boot failed — ClusterIP routing unavailable",
                        metadata: [
                            "node": .string(capturedNodeTag),
                            "error": .string("\(error)"),
                        ]
                    )
                }
            }
        }

        // N-6: A single ServiceProxyController fans out nft rules to all gateways.
        // One set of informers watches and applies to N gateways, reducing watch load.
        Task {
            let serviceProxyController = ServiceProxyController(
                serviceClient: kubeClient,
                endpointSliceClient: RawEndpointSliceClient(rawRestClient: rawRestClient),
                gatewayControls: allGatewayVMs,
                clusterDNS: capturedClusterDNS,
                coreDNSIP: capturedCoreDNSIP,
                logger: Logger(label: "kanata.proxy")
            )
            capturedLogger.info("kanata: ServiceProxyController started",
                                metadata: ["nodes": .stringConvertible(allGatewayVMs.count)])
            await serviceProxyController.run()
        }

        // MARK: - Cluster-level components: ServiceStatusReconciler + HostPortProxy

        // ServiceStatusReconciler watches Services to manage LoadBalancer VIPs cluster-wide.
        // onVIPsChanged triggers ip addr add on the control-plane gateway VM,
        // and ProxyReconciler automatically follows status changes to update nft DNAT (chained design).
        let controlPlaneGateway: any GatewayControl = perNodeStacks.first(where: {
            $0.nodeDescriptor.role == .controlPlane
        })?.gatewayVM ?? NoopGatewayControl()

        let serviceStatusReconciler = ServiceStatusReconciler(
            serviceClient: kubeClient,
            rawRestClient: rawRestClient,
            subnet: desc.subnet,
            vipStart: desc.loadBalancerVIPStart,
            vipEnd: desc.loadBalancerVIPEnd,
            onVIPsChanged: { vips in
                // After VIP allocation/release, apply the diff to the control-plane gateway.
                // If GatewayVM is not yet started, applyVirtualIPs naturally absorbs the error.
                try? await controlPlaneGateway.applyVirtualIPs(vips)
            },
            logger: Logger(label: "kanata.service-status-reconciler")
        )
        let serviceStatusTask = Task {
            await serviceStatusReconciler.run()
        }
        logger.info("kanata: ServiceStatusReconciler started",
                    metadata: ["subnet": .string(desc.subnet),
                               "vipStart": .stringConvertible(desc.loadBalancerVIPStart),
                               "vipEnd": .stringConvertible(desc.loadBalancerVIPEnd)])

        // HostPortProxy: aggregate extraPortMappings from all nodes; skip startup if empty.
        let allExtraPortMappings = desc.nodes.flatMap { $0.extraPortMappings }
        let capturedPodRuntime = podRuntime
        let hostPortProxy: HostPortProxy?
        if !allExtraPortMappings.isEmpty {
            let proxy = HostPortProxy(
                mappings: allExtraPortMappings,
                serviceClient: kubeClient,
                endpointSliceClient: RawEndpointSliceClient(rawRestClient: rawRestClient),
                execRunner: podRuntime,
                findPodUID: { ip in
                    await capturedPodRuntime.findPodUIDByIP(ip)
                },
                findContainerName: { ip in
                    await capturedPodRuntime.findPodContainerNameByIP(ip)
                },
                logger: Logger(label: "kanata.hostport-proxy")
            )
            hostPortProxy = proxy
            Task {
                await proxy.start()
            }
            logger.info("kanata: HostPortProxy started",
                        metadata: ["mappings": .stringConvertible(allExtraPortMappings.count)])
        } else {
            hostPortProxy = nil
            logger.info("kanata: HostPortProxy skipped (no extraPortMappings)")
        }

        // NodePortProxy: bind 0.0.0.0:<nodePort> for each NodePort / LoadBalancer Service on the host.
        // Polls listServices() every 5 s and dynamically opens/closes listen sockets.
        let capturedPodRuntime2 = podRuntime
        let nodePortProxy = NodePortProxy(
            serviceClient: kubeClient,
            endpointSliceClient: RawEndpointSliceClient(rawRestClient: rawRestClient),
            execRunner: podRuntime,
            findPodUID: { ip in
                await capturedPodRuntime2.findPodUIDByIP(ip)
            },
            findContainerName: { ip in
                await capturedPodRuntime2.findPodContainerNameByIP(ip)
            },
            logger: Logger(label: "kanata.nodeport-proxy")
        )
        Task {
            await nodePortProxy.run()
        }
        logger.info("kanata: NodePortProxy started")

        // MARK: - Control-plane-only: StorageClass + PVCProvisioner + etcd descriptive objects
        //
        // Gated to control-plane nodes (controlPlane == "on" / isSelfHostMode) only.
        // StorageClassApplier and EtcdDescriptiveObjectsApplier need the apiserver to be reachable;
        // they are called from a background Task that retries internally (EtcdDescriptiveObjectsApplier)
        // or is wrapped in a retry loop (StorageClassApplier) until the apiserver is available.
        // PVCProvisioner is a long-lived background Task that runs for the cluster lifetime.
        if isSelfHostMode {
            let capturedKubeClient = kubeClient
            let capturedRawRestClient = rawRestClient
            let capturedPaths = paths
            let capturedLogger = logger
            let capturedMetricsServerVersion = cpMetricsServerVersion
            Task {
                // 1. Apply the default "standard" StorageClass once the apiserver is reachable.
                //    Retry with backoff until the apiserver responds.
                var attempt = 0
                while !Task.isCancelled {
                    do {
                        let applier = StorageClassApplier(
                            client: capturedKubeClient,
                            logger: Logger(label: "kanata.storageclass")
                        )
                        try await applier.apply()
                        capturedLogger.info("kanata: StorageClassApplier: 'standard' StorageClass applied")
                        break
                    } catch {
                        attempt += 1
                        let delaySec = min(5 * attempt, 30)
                        capturedLogger.warning(
                            "kanata: StorageClassApplier failed, will retry",
                            metadata: [
                                "attempt": .stringConvertible(attempt),
                                "delaySeconds": .stringConvertible(delaySec),
                                "error": .string("\(error)"),
                            ]
                        )
                        try? await Task.sleep(for: .seconds(delaySec))
                    }
                }

                // 2. Start the PVCProvisioner long-lived control loop.
                let provisioner = PVCProvisioner(
                    pvcClient: capturedKubeClient,
                    pvClient: capturedKubeClient,
                    rawRestClient: capturedRawRestClient,
                    hostPathResolver: { pvName in capturedPaths.dynamicPVDir(pvName: pvName) },
                    logger: Logger(label: "kanata.pvc-provisioner")
                )
                capturedLogger.info("kanata: PVCProvisioner starting")
                Task {
                    await provisioner.run()
                }

                // 3. Apply etcd descriptive PV/PVC (retries internally until apiserver reachable).
                do {
                    let etcdApplier = EtcdDescriptiveObjectsApplier(
                        pvClient: capturedKubeClient,
                        pvcClient: capturedKubeClient,
                        etcdDataDir: capturedPaths.etcdDataDir,
                        logger: Logger(label: "kanata.etcd-descriptive")
                    )
                    try await etcdApplier.apply()
                    capturedLogger.info("kanata: EtcdDescriptiveObjectsApplier: etcd-data PV/PVC applied")
                } catch {
                    capturedLogger.warning(
                        "kanata: EtcdDescriptiveObjectsApplier failed — continuing without etcd descriptive objects",
                        metadata: ["error": .string("\(error)")]
                    )
                }

                // 4. Deploy metrics-server so that `kubectl top nodes` / `kubectl top pods` work.
                //    The kubelet /metrics/resource endpoint is already implemented; metrics-server
                //    scrapes it and registers the metrics.k8s.io/v1beta1 aggregated API.
                //    Uses --kubelet-insecure-tls (kanata kubelet uses self-signed certs).
                let msApplier = MetricsServerApplier(
                    client: capturedKubeClient,
                    version: capturedMetricsServerVersion,
                    logger: Logger(label: "kanata.metrics-server")
                )
                do {
                    try await msApplier.apply()
                    capturedLogger.info("kanata: MetricsServerApplier: metrics-server applied")
                } catch {
                    capturedLogger.warning(
                        "kanata: MetricsServerApplier failed — continuing without metrics-server",
                        metadata: ["error": .string("\(error)")]
                    )
                }
            }
            logger.info("kanata: storage controllers background task started (CP-only)")
        }

        // MARK: - Per-node + shared: launch all components concurrently in a TaskGroup

        // Launch NodeController / PodController / KubeletServer / CSRManager / StaticPodSource
        // for all nodes concurrently. Gateway boot is delegated to the background Tasks above.
        let capturedPerNodeCSRMap = perNodeCSRMap
        try await withThrowingTaskGroup(of: Void.self) { group in
            // Launch all per-node stacks
            for stack in perNodeStacks {
                let capturedNodeController = stack.nodeController
                let capturedPodController = stack.podController
                let capturedKubeletServer = stack.kubeletServer
                let capturedSps = stack.staticPodSource

                group.addTask {
                    // N-8 compliant: NodeController uses config.kubeletPort (= nodeDesc.kubeletPort)
                    // for daemonEndpoints advertisement and attaches node=<name> to Logger on startup.
                    try await capturedNodeController.start()
                }
                group.addTask {
                    // N-7 compliant: PodController passes the nodeNetworkContext injected at init to startPod.
                    // Logger label is also separated as "kanata.podcontroller.<node>".
                    try await capturedPodController.start()
                }
                group.addTask {
                    // N-9: KubeletServer listens on KubeletServerConfig.port.
                    // nodeDesc.kubeletPort is set per-node, so separate-port listening is achieved.
                    try await capturedKubeletServer.start()
                }

                // FSEvents monitoring loop for the static pod source (active on the host node only).
                // While runStaticPodLoop inside PodController consumes events,
                // the source's run() is also started here to begin watching the manifest directory.
                if let source = capturedSps, let sps = source as? StaticPodSource {
                    group.addTask {
                        await sps.run()
                    }
                }
            }

            // N-9: Each CSRManager starts a per-node renewal loop.
            for (_, nodeCSR) in capturedPerNodeCSRMap {
                let capturedMgr = nodeCSR.manager
                group.addTask {
                    await capturedMgr.run()
                }
            }

            // SIGTERM / SIGINT graceful shutdown:
            //   launchd bootout sends SIGTERM. Upon receipt, stop all managed pod VMs then
            //   cancel the main loop. This allows netd to be stopped after pod-shim releases vmnet
            //   (DeleteCluster bootout order: node → netd).
            // Disable the default disposition (immediate exit) with signal(SIG*, SIG_IGN) first,
            // then handle via DispatchSource (same pattern as kanata-netd).
            group.addTask {
                signal(SIGTERM, SIG_IGN)
                signal(SIGINT, SIG_IGN)
                // Why .global(): if startup tasks block the main queue, SIGTERM handlers queued
                // on .main may stall, causing launchd's ExitTimeout (300s) to be exceeded,
                // leading to SIGKILL → vmnet leak. Using .global() guarantees immediate delivery.
                // cont.resume() is called exactly once: the handler cancels both sources before
                // calling resume(), so double invocation cannot happen.
                let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
                let sigintSource  = DispatchSource.makeSignalSource(signal: SIGINT,  queue: .global())
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let handler: () -> Void = {
                        sigtermSource.cancel()
                        sigintSource.cancel()
                        cont.resume()
                    }
                    sigtermSource.setEventHandler(handler: handler)
                    sigintSource.setEventHandler(handler: handler)
                    sigtermSource.resume()
                    sigintSource.resume()
                }
            }
            do {
                try await group.next()
                group.cancelAll()
            } catch {
                group.cancelAll()
                logger.error("kanata error: \(error)")
                throw error
            }
        }

        // Graceful shutdown: stop cluster-level components first.
        // HostPortProxy is cancelled immediately (terminates the accept loop + closes in-flight relays).
        hostPortProxy?.stop()
        // NodePortProxy is stopped to cancel all dynamic nodePort listeners and in-flight relays.
        nodePortProxy.stop()
        // Cancel the ServiceStatusReconciler Task to terminate the reconcile loop.
        serviceStatusTask.cancel()
        logger.info("kanata: ServiceStatusReconciler / HostPortProxy / NodePortProxy stopped")

        // Graceful shutdown: stop all pod VMs before exiting.
        // Use gracePeriodSeconds=30 to complete within launchd's ExitTimeout
        // (300s; see nodeExitTimeoutSeconds in nodePlistContent).
        // pod-host integration means one process hosts many pod VMs, but stopAllPods stops them in parallel,
        // so even with many pods, completion within 300s is assumed.
        // This ensures DeleteCluster can finish after CFRelease of the vmnet network.
        logger.info("kanata: graceful shutdown — stopping all pod VMs")
        await podRuntime.stopAllPods(gracePeriodSeconds: 30)
        logger.info("kanata: all pod VMs stopped")

        // Shutdown all node controllers
        for stack in perNodeStacks {
            await stack.nodeController.shutdown()
        }
        logger.info("kanata stopped")
    }
}

// MARK: - CoreDNS config dir preparation (M18: CoreDNS static pod relocation)

/// Creates the CoreDNS config directory and writes a Corefile and an empty cluster.hosts.
/// Must be called before `ControlPlaneStaticPods.materialize()`.
/// virtiofs mounts a directory snapshot at startPod time, so the directory and files
/// must be in place before the CoreDNS Pod's startPod is called.
///
/// The Corefile uses a two-block design (ADR-0026, docs/planning/F-external-dns.md):
/// - Block 1: authoritative for cluster.local + reverse zones (hosts plugin, no fallthrough).
/// - Block 2: catches all other names (`.`) and forwards to discovered host DNS + public fallback.
/// External forwarding is now enabled; the old ADR-0011 constraint (gateway egress blocked) no longer holds.
private func prepareCoreDNSConfigDir(
    at configDir: String,
    clusterDNS: String,
    podSubnet: String,
    serviceSubnet: String,
    logger: Logger
) throws {
    let fm = FileManager.default
    try fm.createDirectory(atPath: configDir, withIntermediateDirectories: true)

    let corefilePath = "\(configDir)/Corefile"
    let hostsPath = "\(configDir)/cluster.hosts"

    // Discover host DNS resolvers, filter for safety (no loopback/link-local/cluster IPs),
    // and append public fallback 1.1.1.1/8.8.8.8. See docs/planning/F-external-dns.md §1.
    let upstreams = resolveUpstreamDNS(
        clusterDNS: clusterDNS,
        podSubnet: podSubnet,
        serviceSubnet: serviceSubnet,
        logger: logger
    )
    let corefile = buildCoreDNSCorefile(upstreams: upstreams)
    try corefile.write(toFile: corefilePath, atomically: true, encoding: .utf8)

    // Empty hosts file (initial state with no ClusterIP entries yet)
    if !fm.fileExists(atPath: hostsPath) {
        try "".write(toFile: hostsPath, atomically: true, encoding: .utf8)
    }

    logger.debug("kanata: CoreDNS config dir prepared", metadata: ["dir": .string(configDir)])
}

