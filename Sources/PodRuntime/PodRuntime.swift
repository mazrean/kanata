import Foundation
import Logging

// MARK: - ContainerRuntimeStatus

/// Runtime state of a single container. Used by PodController for NodeStatus PUT.
public struct ContainerRuntimeStatus: Sendable {
    public let name: String
    public let ready: Bool
    public let restartCount: Int32
    public let image: String
    public let imageID: String
    public let containerID: String
    public let startedAt: Date?
    /// Exit code of the previous instance (non-nil only after a restart). Maps to K8s lastState.terminated.exitCode.
    public let lastExitCode: Int32?
    /// Termination time of the previous instance (non-nil only after a restart). Maps to K8s lastState.terminated.finishedAt.
    public let lastFinishedAt: Date?
    /// Start time of the previous instance (non-nil only after a restart). Maps to K8s lastState.terminated.startedAt.
    public let lastStartedAt: Date?
    /// Exit code for a terminal (Succeeded/Failed) container. Non-nil when this container has permanently stopped.
    /// Maps to K8s containerStatus.state.terminated.exitCode.
    /// Distinct from lastExitCode, which is the *previous* instance's code when the container is restarting.
    public let terminatedExitCode: Int32?
    /// Reason for the terminal state (e.g. "Completed", "Error", "OOMKilled").
    /// Maps to K8s containerStatus.state.terminated.reason.
    /// Nil means the caller should infer: "Completed" when exitCode==0, "Error" otherwise.
    public let terminatedReason: String?
    /// Reason for a waiting state (e.g. "ErrImagePull", "ImagePullBackOff").
    /// Non-nil causes buildContainerStatusEntry to emit state.waiting instead of state.terminated.
    public let waitingReason: String?

    public init(
        name: String,
        ready: Bool,
        restartCount: Int32 = 0,
        image: String,
        imageID: String,
        containerID: String,
        startedAt: Date? = nil,
        lastExitCode: Int32? = nil,
        lastFinishedAt: Date? = nil,
        lastStartedAt: Date? = nil,
        terminatedExitCode: Int32? = nil,
        terminatedReason: String? = nil,
        waitingReason: String? = nil
    ) {
        self.name = name
        self.ready = ready
        self.restartCount = restartCount
        self.image = image
        self.imageID = imageID
        self.containerID = containerID
        self.startedAt = startedAt
        self.lastExitCode = lastExitCode
        self.lastFinishedAt = lastFinishedAt
        self.lastStartedAt = lastStartedAt
        self.terminatedExitCode = terminatedExitCode
        self.terminatedReason = terminatedReason
        self.waitingReason = waitingReason
    }
}

// MARK: - PodRuntimeStatus

/// Runtime state of a single Pod. Used by PodController for Pod status PUT.
public struct PodRuntimeStatus: Sendable {
    public let podUID: String
    /// K8s PodPhase: "Pending" / "Running" / "Succeeded" / "Failed"
    public let phase: String
    /// IP assigned to the Pod (within the vmnet subnet; nil until Running).
    public let podIP: String?
    /// Status of regular containers (spec.containers) → maps to K8s containerStatuses.
    public let containerStatuses: [ContainerRuntimeStatus]
    /// Status of init containers (spec.initContainers) → maps to K8s initContainerStatuses.
    public let initContainerStatuses: [ContainerRuntimeStatus]
    public let startTime: Date?

    public init(
        podUID: String,
        phase: String,
        podIP: String? = nil,
        containerStatuses: [ContainerRuntimeStatus] = [],
        initContainerStatuses: [ContainerRuntimeStatus] = [],
        startTime: Date? = nil
    ) {
        self.podUID = podUID
        self.phase = phase
        self.podIP = podIP
        self.containerStatuses = containerStatuses
        self.initContainerStatuses = initContainerStatuses
        self.startTime = startTime
    }
}

// MARK: - PodRuntimeError

public enum PodRuntimeError: Error, CustomStringConvertible {
    case podNotFound(uid: String)
    case shimLaunchFailed(uid: String, reason: String)
    case imagePullFailed(image: String, reason: String)
    case ipAllocationFailed(uid: String)
    /// An init container exited with a non-zero exit code.
    /// The Pod phase should be set to Failed and no regular containers should be started.
    case initContainerFailed(uid: String, containerName: String, exitCode: Int32)

    public var description: String {
        switch self {
        case .podNotFound(let uid):
            return "Pod not found in runtime: \(uid)"
        case .shimLaunchFailed(let uid, let reason):
            return "Shim launch failed for \(uid): \(reason)"
        case .imagePullFailed(let image, let reason):
            return "Image pull failed for \(image): \(reason)"
        case .ipAllocationFailed(let uid):
            return "IP allocation failed for \(uid)"
        case .initContainerFailed(let uid, let containerName, let exitCode):
            return "Init container '\(containerName)' in pod \(uid) failed with exit code \(exitCode)"
        }
    }
}

// MARK: - NodeNetworkContext

/// Node network context passed to startPod.
///
/// Generated by PodController-i from the node's NodeDescriptor and passed through.
/// Not embedded in PodSpec itself (infrastructure context is kept out of K8s object data types).
public struct NodeNetworkContext: Sendable {
    /// IP of this node's gateway VM (e.g. "192.168.200.5", "192.168.200.6", ...).
    /// Set as the pod VM's NATNetworkInterface.ipv4Gateway (becomes the guest Linux default route).
    /// Not used when starting the gateway VM itself — the gateway VM uses owner.actualGateway (.1).
    public let gatewayIP: String

    /// IPv6 address of this node's gateway VM (e.g. "fd00:0:0:d2::5").
    /// When non-nil, set as the pod VM's VmnetNetwork.Interface ipv6Gateway (becomes the guest Linux
    /// IPv6 default route). Nil when the vmnet network does not provide an IPv6 prefix — in that
    /// case IPv4-only behaviour is fully preserved.
    /// Not used when starting the gateway VM itself — the gateway VM uses owner.actualIPv6Gateway (.::1).
    public let gatewayIPv6: String?

    /// UID used for the gateway VM's shim socket (e.g. "kanata-gateway-host", "kanata-gateway-worker1").
    /// Passed as the argument to PodRuntimeImpl.gatewaySocketPath(uid:).
    public let gatewayUID: String

    /// When true, the pod uses the vmnet host bridge (.1) as NATNetworkInterface.ipv4Gateway
    /// instead of the gateway VM IP. Used for CP static pods (apiserver/etcd/coredns, etc.).
    /// This lets vmnet DHCP correctly register the pod's MAC→IP mapping,
    /// enabling direct ARP/TCP access from the host (APIServerProxy, etc.).
    public let useHostGateway: Bool

    /// Kubernetes service CIDR (e.g. "10.96.0.0/12"). Sourced from ClusterDescriptor.serviceCIDR.
    /// Used to inject a specific route for the ClusterIP range into pods whose default gateway is
    /// the host bridge (.1) rather than the gateway VM — i.e. CP static pods (useHostGateway=true).
    /// Empty string means no route injection is performed (backward-compatible default).
    public let serviceCIDR: String

    /// Name of the Kubernetes Node this pod belongs to.
    /// Used by PodRuntimeImpl.collectMetrics(forNode:) to return only the pods
    /// scheduled on the requesting node's KubeletServer, preventing duplicate metrics
    /// when multiple nodes scrape the same shared PodRuntimeImpl.
    /// Empty string is the backward-compatible default (metrics unfiltered).
    public let nodeName: String

    public init(
        gatewayIP: String,
        gatewayIPv6: String? = nil,
        gatewayUID: String,
        useHostGateway: Bool = false,
        serviceCIDR: String = "",
        nodeName: String = ""
    ) {
        self.gatewayIP = gatewayIP
        self.gatewayIPv6 = gatewayIPv6
        self.gatewayUID = gatewayUID
        self.useHostGateway = useHostGateway
        self.serviceCIDR = serviceCIDR
        self.nodeName = nodeName
    }
}

// MARK: - ClusterIP route helpers

/// In-VM absolute path of the kanata-probe binary, injected into every Pod VM via virtiofs.
/// Hardcoded to match PodShimService.kanataProbePath (and ProbeRunner.kanataProbePath); those are
/// `private static let` so they cannot be referenced cross-module — kept in lock-step by this comment.
let kanataProbePath = "/run/kanata/bin/kanata-probe"

/// Returns the argv for injecting a service-CIDR-specific route into a guest VM via kanata-probe.
///
/// CP static pods (apiserver/etcd/coredns) run from upstream **distroless** images, so neither a
/// shell nor iproute2 (`ip`) exists in the container rootfs/netns. Exec runs inside that netns,
/// so the route must be applied by kanata-probe — the static binary virtiofs-injected into every
/// Pod VM at `/run/kanata/bin/kanata-probe` — via its netlink-based `route` subcommand. The
/// `route replace` form is idempotent across reconciles/reboots (mirrors `ip route replace`).
///
/// Pure / testable — no I/O or async. Returned array is passed verbatim to execInPod.
/// Example: ["/run/kanata/bin/kanata-probe", "route", "replace", "10.96.0.0/12", "via", "192.168.100.5", "dev", "eth0"]
///
/// - Parameters:
///   - serviceCIDR: Kubernetes service CIDR string (e.g. "10.96.0.0/12").
///   - gatewayIP:   Gateway VM IP that performs ClusterIP DNAT (e.g. "192.168.100.5").
public func clusterIPRouteArgs(serviceCIDR: String, gatewayIP: String) -> [String] {
    [kanataProbePath, "route", "replace", serviceCIDR, "via", gatewayIP, "dev", "eth0"]
}

/// Returns true when this pod needs the service-CIDR route injected into its guest.
///
/// Predicate: `useHostGateway == true && !isGatewayPod && !serviceCIDR.isEmpty`.
/// CP static pods (apiserver/etcd/coredns) have useHostGateway=true so their default
/// route points at the vmnet host bridge (.1) rather than the gateway VM, which means
/// ClusterIP packets cannot reach the gateway VM for DNAT unless a specific route is added.
///
/// Pure / testable — no I/O or async.
public func needsClusterIPRoute(useHostGateway: Bool, isGatewayPod: Bool, serviceCIDR: String) -> Bool {
    useHostGateway && !isGatewayPod && !serviceCIDR.isEmpty
}

// MARK: - PodRuntime protocol

/// Protocol for managing the VM lifecycle of Pods.
///
/// Responsibilities:
/// - `startPod`: pull image → start shim process → obtain IP → return Running state
/// - `stopPod`: graceful deletion (SIGTERM → grace period → SIGKILL)
/// - `getPodStatus`: return the current runtime state (via UDS gRPC communication with the shim)
/// - `recoverPods`: after a kanata restart, read pidfile/run-dir and reconnect live shims
///
/// Implementation: `PodRuntime` actor (`Sources/PodRuntime/PodRuntimeImpl.swift`).
/// For testing: `FakePodRuntime` (`Sources/PodRuntime/PodRuntime+Testing.swift`).
public protocol PodRuntime: Sendable {
    /// Starts a Pod. On completion, phase is Running or an error is thrown.
    ///
    /// When `pod.podIP` is empty, the runtime allocates an IP internally.
    /// When `pod.podIP` is non-empty, that IP is used (i.e. PodController pre-allocated
    /// the IP before calling Resolver and injected it via `PodSpec.withPodIP(_:)`).
    ///
    /// Pass the node's gateway IP / gateway UID in `nodeContext` (N-4).
    /// When starting the gateway VM itself (uid matches the gateway UID),
    /// PodRuntimeImpl uses owner.actualGateway (.1) instead of nodeContext.gatewayIP.
    func startPod(pod: PodSpec, nodeContext: NodeNetworkContext) async throws -> PodRuntimeStatus

    /// Stops a Pod. Forces termination after `gracePeriod` has elapsed.
    func stopPod(uid: String, gracePeriod: Duration) async throws

    /// Returns the current state of the Pod with the specified UID. Returns nil if the shim is not found.
    func getPodStatus(uid: String) async throws -> PodRuntimeStatus?

    /// Reconnects live shims and restores state after a kanata restart.
    func recoverPods() async throws -> [PodRuntimeStatus]

    /// Pre-allocates a Pod IP from the IP pool.
    /// Used by PodController to allocate an IP before passing it to Resolver.
    /// Throws `PodRuntimeError.ipAllocationFailed` on failure.
    func allocatePodIP(uid: String) async throws -> String

    /// Releases a pre-allocated IP. Used for rollback when startPod fails.
    func releasePodIP(ip: String) async

    /// Reserves a fixed IP in the IP pool. Used when an IP is externally predetermined, e.g. for static pods.
    /// Only registers it in allocatedIPs to prevent duplicate allocation; does not assign a number.
    /// Same role as GatewayVM's reserveGatewayIP.
    func reservePodIP(_ ip: String) async

    /// Registers a callback invoked when a shim exits (naturally / Succeeded / Failed).
    /// Only the uid is passed. PodController responds by running getPod → reconcilePod
    /// to transition the phase to Succeeded or Failed.
    func setExitCallback(_ callback: @escaping @Sendable (String) async -> Void) async

    /// Gracefully stops all managed Pod VMs.
    ///
    /// Called on run-node graceful shutdown (SIGTERM received).
    /// Stops each Pod in order: StopPod RPC → grace wait → SIGTERM.
    /// SIGKILL is not used to prevent vmnet leaks.
    /// Waits until all Pods have stopped or `timeout` seconds have elapsed.
    func stopAllPods(gracePeriodSeconds: UInt32) async

    /// Executes a command inside a running pod's container via the shim Exec RPC.
    ///
    /// Mirrors the pattern used by GatewayVM.execViaShim: opens a gRPC streaming Exec call
    /// over the pod's UDS shim socket and returns the exit code plus captured stdout/stderr.
    ///
    /// Best-effort: callers should log a warning on non-zero exit or error rather than failing.
    /// Returns nil when the pod's shim socket is not found (pod not yet running, or already stopped).
    func execInPod(uid: String, containerID: String, args: [String]) async throws -> PodExecResult?
}

// MARK: - PodExecResult

/// Result of a guest exec command (execInPod).
public struct PodExecResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

// MARK: - VolumeSpec

/// Concrete volume definition at the Pod level.
/// Created by PodController (Resolver) and passed by PodRuntime to the shim's CreatePod RPC.
/// The shim uses it as a hostPath + virtiofs share tag.
public struct VolumeSpec: Sendable {
    /// Volume name (K8s volume.name). Corresponds to ContainerVolumeMount.volumeName.
    public let name: String
    /// Materialized host-side path (e.g. ~/.kanata/run/pods/<uid>/volumes/<name>).
    public let hostPath: String
    /// When true, prohibits writes from the guest side (per-share ro).
    public let readOnly: Bool

    public init(name: String, hostPath: String, readOnly: Bool = false) {
        self.name = name
        self.hostPath = hostPath
        self.readOnly = readOnly
    }
}

// MARK: - ContainerVolumeMount

/// Per-container volume mount point specification.
/// Included in ContainerSpec.volumeMounts and references a Pod's VolumeSpec.name.
public struct ContainerVolumeMount: Sendable {
    public let volumeName: String
    public let mountPath: String
    public let readOnly: Bool
    /// K8s volumeMounts[].subPath: relative path within the volume to mount at mountPath.
    /// When non-nil, the virtiofs share source is narrowed to hostPath/subPath (a single file or subdirectory).
    public let subPath: String?

    public init(volumeName: String, mountPath: String, readOnly: Bool = false, subPath: String? = nil) {
        self.volumeName = volumeName
        self.mountPath = mountPath
        self.readOnly = readOnly
        self.subPath = subPath
    }
}

// MARK: - VolumeMount (backward-compatibility alias)

/// Alias retained for backward compatibility. New code should use VolumeSpec + ContainerVolumeMount.
@available(*, deprecated, renamed: "VolumeSpec")
public typealias VolumeMount = VolumeSpec

// MARK: - ContainerRestarter

/// Callback protocol for restarting containers on liveness probe failure.
/// Implemented by PodRuntimeImpl (restarts together with the VM — ADR-0006 Case A).
public protocol ContainerRestarter: Sendable {
    /// Restarts the specified container.
    /// ADR-0006: Individual container restart is not possible, so the Pod's VM is restarted.
    /// No-ops when restartPolicy is Never.
    /// - podUID: Pod UID
    /// - containerName: Container name (for logging)
    func restartContainer(podUID: String, containerName: String) async
}

// MARK: - RestartPolicy

/// Pod restart policy. Maps to K8s spec.restartPolicy.
public enum RestartPolicy: String, Sendable, Codable {
    /// Always restart (default).
    case always = "Always"
    /// Restart only on failure (non-zero exit code).
    case onFailure = "OnFailure"
    /// Never restart.
    case never = "Never"
}

// MARK: - DNSPolicy

/// Pod DNS policy. Maps to K8s spec.dnsPolicy.
public enum DNSPolicy: String, Sendable, Codable {
    /// Use the cluster DNS (10.96.0.10) and inject search domains. Default.
    case clusterFirst = "ClusterFirst"
    /// Copy the host (Mac) /etc/resolv.conf as-is and also append the cluster DNS.
    case clusterFirstWithHostNet = "ClusterFirstWithHostNet"
    /// Copy the host (Mac) /etc/resolv.conf as-is.
    case `default` = "Default"
    /// Use only dnsConfig.
    case none = "None"
}

// MARK: - PodDNSConfig

/// Pod-level DNS configuration. Maps to K8s spec.dnsConfig.
public struct PodDNSConfig: Sendable, Codable {
    /// Overriding nameserver IP list (used with dnsPolicy=None, etc.).
    public let nameservers: [String]
    /// Overriding search domain list.
    public let searches: [String]
    /// Entries appended to the options line in resolv.conf (e.g. "ndots:5").
    public let options: [String]

    public init(nameservers: [String] = [], searches: [String] = [], options: [String] = []) {
        self.nameservers = nameservers
        self.searches = searches
        self.options = options
    }

    public static let empty = PodDNSConfig()
}

// MARK: - PodSpec

/// Pod specification passed from PodController to PodRuntime.
/// Defined as a thin wrapper so SwiftkubeModel does not need to be imported into PodRuntime.
public struct PodSpec: Sendable {
    public let uid: String
    public let namespace: String
    public let name: String
    /// Init containers (executed in definition order).
    public let initContainers: [ContainerSpec]
    /// Regular containers.
    public let containers: [ContainerSpec]
    /// Concrete Pod-level volume definitions (Resolver has already materialized the hostPath).
    public let volumes: [VolumeSpec]
    /// Number of CPU cores requested by the Pod (converted from millicores to cores).
    public let cpus: Int
    /// Memory bytes requested by the Pod.
    public let memoryBytes: Int64
    /// Assigned Pod IP. Injected by PodRuntime after the IP is determined in startPod.
    /// May be "" (empty) when PodController calls Resolver before the IP is known.
    /// PodRuntime injects the downwardAPI status.podIP env var after the IP is determined.
    public let podIP: String
    /// Pod restart policy. Defaults to .always.
    public let restartPolicy: RestartPolicy
    /// DNS policy. Defaults to .clusterFirst.
    public let dnsPolicy: DNSPolicy
    /// Additional DNS configuration (overrides for nameservers / searches / options).
    public let dnsConfig: PodDNSConfig
    /// Kernel path override. When nil, PodRuntimeImpl uses its default kernel.
    /// Set only when a specific Pod (e.g. gateway VM) requires a different kernel.
    public let kernelPathOverride: String?
    /// VM hostname. Standard k8s behaviour: spec.hostname if set, otherwise metadata.name.
    /// StatefulSet sets spec.hostname to the ordinal pod name (e.g. "web-0").
    public let hostname: String

    public init(
        uid: String,
        namespace: String,
        name: String,
        initContainers: [ContainerSpec] = [],
        containers: [ContainerSpec],
        volumes: [VolumeSpec] = [],
        cpus: Int = 1,
        memoryBytes: Int64 = 512 * 1024 * 1024,
        podIP: String = "",
        restartPolicy: RestartPolicy = .always,
        dnsPolicy: DNSPolicy = .clusterFirst,
        dnsConfig: PodDNSConfig = .empty,
        kernelPathOverride: String? = nil,
        hostname: String = ""
    ) {
        self.uid = uid
        self.namespace = namespace
        self.name = name
        self.initContainers = initContainers
        self.containers = containers
        self.volumes = volumes
        self.cpus = cpus
        self.memoryBytes = memoryBytes
        self.podIP = podIP
        self.restartPolicy = restartPolicy
        self.dnsPolicy = dnsPolicy
        self.dnsConfig = dnsConfig
        self.kernelPathOverride = kernelPathOverride
        self.hostname = hostname
    }

    /// Returns a new PodSpec with the specified podIP injected after the IP has been determined.
    public func withPodIP(_ ip: String) -> PodSpec {
        PodSpec(
            uid: uid,
            namespace: namespace,
            name: name,
            initContainers: initContainers,
            containers: containers,
            volumes: volumes,
            cpus: cpus,
            memoryBytes: memoryBytes,
            podIP: ip,
            restartPolicy: restartPolicy,
            dnsPolicy: dnsPolicy,
            dnsConfig: dnsConfig,
            kernelPathOverride: kernelPathOverride,
            hostname: hostname
        )
    }
}

// MARK: - ContainerSpec

public struct ContainerSpec: Sendable {
    public let name: String
    public let image: String
    public let command: [String]
    public let args: [String]
    /// Resolved environment variables (all plain value / valueFrom / envFrom forms already expanded).
    public let env: [String: String]
    /// Per-container volume mount specifications.
    public let volumeMounts: [ContainerVolumeMount]

    public init(
        name: String,
        image: String,
        command: [String] = [],
        args: [String] = [],
        env: [String: String] = [:],
        volumeMounts: [ContainerVolumeMount] = []
    ) {
        self.name = name
        self.image = image
        self.command = command
        self.args = args
        self.env = env
        self.volumeMounts = volumeMounts
    }
}
