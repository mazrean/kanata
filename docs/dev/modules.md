# Module Map

Lists the responsibilities, key types, and dependencies of each module under `Sources/`.
The authoritative source for module structure is the target definitions in `Package.swift`.

---

## Executable Targets

### `kanata`

**Role**: Entry point for the agent binary. Handles CLI flag parsing, initialization of all components, and dependency injection.

**Key Types / Entry Points**

| File | Description |
|---|---|
| `KanataCommand.swift` | `@main Kanata: AsyncParsableCommand` — CLI flag definitions and component startup |
| `BootEnvironment.swift` | Boot environment detection and runtime condition checks |
| `ClientCSRBootstrapper.swift` | bootstrap token → node client cert acquisition flow (ADR-0013) |
| `Version.swift` | `KanataVersion.current` — used by the `--version` flag |

**Dependent modules**: `KanataCore`, `NodeController`, `PodController`, `PodRuntime`, `KubeletServer`, `GatewayVM`, `StaticPodSource`, `ControlPlane`, `ClusterManager`

---

## Libraries

### `KanataCore`

**Role**: Core types and utilities used by kanata. Includes logging initialization, configuration, and a low-level HTTP client.

**Key Types**

| Type | Description |
|---|---|
| `KanataConfig` | Agent-wide startup configuration (`nodeName`, `kubeconfigPath`, `kubeletPort`, `staticPodPath`, etc.) |
| `RawRestClient` | Raw HTTP/JSON access to the apiserver. Supports raw JSON PUT without being constrained to SwiftkubeModel types |
| `PodLogIndex` | Index mapping Pod UID to log file paths |
| `PortForwardIndex` | Port-forward session management |
| `ImageRefUtils` | OCI image reference normalization |
| `NetworkUtils` | Host IP address retrieval |
| `bootstrapLogging()` | swift-log initialization |

**Dependencies**: `Containerization`, `AsyncHTTPClient`, `SwiftkubeClient`, `Logging`

---

### `KanataShimAPI`

**Role**: In-process IPC contract between `PodHost` (`PodShimService`) and `PodRuntime`. Provides hand-written Swift stubs for `shim.proto`. Used over loopback UDS gRPC.

**Key Types**

| Type | Description |
|---|---|
| `ShimMessages.swift` | Proto message types (`ShimV1_CreatePodRequest`, etc.) |
| `ShimService.swift` | Type definitions for the `PodShim` gRPC service |
| `shim.proto` | IPC protocol specification (for reference) |

Service RPCs: `CreatePod`, `Status`, `StopPod`, `Exec` (bidi streaming), `Statistics`.

**Dependencies**: `GRPCCore`, `GRPCProtobuf`

---

### `VmnetSupport`

**Role**: Library that manages ownership of a vmnet framework `VmnetNetwork` in-process.
vmnet network ownership is held directly within the `kanata` process; no external daemon required (M23 Stage A).

**Key Types**

| Type | Description |
|---|---|
| `VmnetNetworkOwner` | Lifecycle management for `VmnetNetwork` |

**Dependencies**: `vmnet` (linker framework)

---

### `PodHost`

**Role**: Library that manages one `PodShimService` per Pod in-process.
`VZVirtualMachine`, `VmnetNetwork`, and `LinuxPod` are owned by this module.
Socket path: `/tmp/kanata-shim-<pod-uid>.sock` (loopback UDS gRPC).

**Key Types**

| Type | Description |
|---|---|
| `PodShimService` | `PodShim` gRPC service implementation (`CreatePod`, `Status`, `StopPod`, `Exec`, `Statistics`) |
| `CRILogWriter` | Writes container logs in CRI log format (`<ts> <stream> <flags> <msg>`) |

**Dependencies**: `KanataCore`, `KanataShimAPI`, `VmnetSupport`, `Containerization`, `ContainerizationOCI`, `ContainerizationExtras`, `GRPCCore`

---

### `NodeController`

**Role**: Handles Kubernetes Node object registration, Lease renewal, and NodeStatus PUT.
In a multi-node configuration, N instances are launched per `NodeDescriptor` (ADR-0023).
Each instance holds the `nodeName`, `kubeletPort`, `gatewayIP`, and role label of its own node.

**Key Types**

| Type | Description |
|---|---|
| `NodeController` | Node registration loop and Lease heartbeat. Abstracted via `K8sNodeClient` / `K8sLeaseClient` protocols for testability |
| `K8sNodeClient` | `getNode` / `createNode` protocol (production: `KubernetesClient` adapter) |
| `K8sLeaseClient` | `getLease` / `createLease` / `updateLease` protocol |

NodeStatus raw JSON PUT is performed via `RawRestClient`
(because SwiftkubeModel does not have the `declaredFeatures` field).

**Dependencies**: `KanataCore`, `SwiftkubeClient`, `SwiftkubeModel`, `Logging`

---

### `PodController`

**Role**: Receives Pod watch events from the apiserver and manages start/delete instructions to `PodRuntime`, Pod status updates, and Kubernetes Event emission.
In a multi-node configuration, N instances are launched per `NodeDescriptor`, filtering by `spec.nodeName`.
Each instance passes its node's `NodeNetworkContext` (`gatewayIP`, `gatewayUID`) to `PodRuntime` at `startPod` time, configuring the pod's default route and gateway association (ADR-0023 D-5).

**Key Types**

| Type | Description |
|---|---|
| `PodController` | Main actor. Executes reconcile driven by a work queue |
| `PodInformer` | Wraps the apiserver Pod watch stream and supplies `ADDED/MODIFIED/DELETED` events |
| `ProbeRunner` | Executes liveness / readiness / startup probes |
| `Resolver` | Pod DNS resolution (resolv.conf generation) |
| `TokenManager` | ServiceAccount token rotation management |

Accepts a source conforming to `StaticPodEventSource` (= `StaticPodSource`) via DI,
and processes it in the same work queue as the apiserver watch.

**Dependencies**: `KanataCore`, `PodRuntime`, `StaticPodSource`, `SwiftkubeClient`, `SwiftkubeModel`, `Logging`

---

### `PodRuntime`

**Role**: Manages Pod VM lifecycle. Handles launching in-process `PodHost`, loopback gRPC connections, IP assignment, and recovery.

**Key Types**

| Type | Description |
|---|---|
| `PodRuntime` | Protocol: `startPod`, `stopPod`, `statusPod`, `execInPod`, `statistics`, etc. |
| `PodRuntimeImpl` | Implementation actor. Manages `PodHost` startup, loopback UDS gRPC client, and IP pool |
| `PodRuntimeImpl+ExecRunner` | exec streaming implementation |
| `PodRuntimeImpl+PortForwardIndex` | Port-forward session index management |

On startup, also detects and cleans up orphaned socket/PID files.
`recoverPods` reconnects to existing in-process shim services after a kanata restart.

**Dependencies**: `KanataCore`, `KanataShimAPI`, `PodHost`, `VmnetSupport`, `Containerization`, `GRPCCore`, `GRPCNIOTransportHTTP2`, `GRPCProtobuf`, `Logging`

---

### `KubeletServer`

**Role**: kubelet-compatible HTTPS server. Accepts connections from the apiserver and `kubectl`.
In a multi-node configuration, N instances each listen on separate ports per `NodeDescriptor` (ADR-0023).
The serving certificate SAN includes the names of all nodes (ADR-0023 N-12).

**Key Types**

| Type | Description |
|---|---|
| `KubeletServer` | Hummingbird-based HTTPS server actor. Manages routing and TLS configuration |
| `KubeletServerConfig` | Configuration for bind address, port, certificate IP, etc. |
| `CSRManager` | kubelet-serving CSR submission, retrieval, and rotation |
| `ServingCertHolder` | Hot-swap management of TLS serving certificates |
| `PeerCertCaptureTLSChannel` / `PeerCertCaptureHandler` | mTLS peer cert capture (ADR-0013 walls #7–#9) |
| `SubjectAccessReviewer` | Authorization check for exec/logs (via SAR, resource=`nodes/proxy`) |
| `TokenAuthenticator` | Bearer token authentication (TokenReview API) |
| `AttachBridge` / `PortForwardBridge` | WebSocket ↔ shim connection bridge for attach / portforward |
| `WebSocketCodec` | `v5.channel.k8s.io` WebSocket codec |
| `SPDYFramer` | SPDY stub (rejects connections; SPDY is not supported) |
| `LogReader` | CRI log file reader (supports follow mode) |

**Dependencies**: `KanataCore`, `Hummingbird`, `HummingbirdTLS`, `HummingbirdWebSocket`, `NIOExtras`, `Logging`

---

### `GatewayVM`

**Role**: Manages the gateway VM and provides the control plane for Service/DNS.
In a multi-node configuration, each node has an independent `GatewayVM` instance (ADR-0023).

**Key Types**

| Type | Description |
|---|---|
| `GatewayControl` | Protocol: `ensureRunning`, `applyNftRuleset`, `applyDNSZone` |
| `GatewayVM` | `GatewayControl` implementation actor. Manages the gateway pseudo-Pod shim. UID, IP, and socket are independent per node |
| `ServiceInformer` | Informer that watches Services from the apiserver |
| `EndpointSliceInformer` | Informer that watches EndpointSlices from the apiserver |
| `ServiceProxyController` | Receives Service/EndpointSlice changes and fans out to N GatewayVMs via `ProxyReconciler` / `DnsZoneReconciler` |
| `ProxyReconciler` | Generates nft rulesets and applies them via `GatewayControl.applyNftRuleset` |
| `DnsZoneReconciler` | Generates a hosts-file-format DNS zone and applies it via `GatewayControl.applyDNSZone` |
| `RawEndpointSlice` | Parses EndpointSlice fields not present in SwiftkubeModel from raw JSON |
| `ResourceMetrics` | Resource usage metrics for the gateway VM |

The gateway pseudo-Pod UID is `"kanata-gateway"` in single-node mode, and `"kanata-gateway-<nodeName>"` in multi-node mode.
Pod IPs are assigned per node as `podSubnet.5` / `.6` / `.7` / …
The gateway VM's own default route points to `podSubnet.1` (vmnet host bridge).
Regular pods' default routes point to their node's GatewayVM IP; the GatewayVM handles masquerade to the internet.

**Dependencies**: `KanataCore`, `KanataShimAPI`, `PodRuntime`, `Containerization`, `SwiftkubeModel`, `GRPCCore`, `GRPCNIOTransportHTTP2`, `Logging`

---

### `StaticPodSource`

**Role**: Watches the static pod manifest directory and supplies `StaticPodEvent`s to `PodController`.

**Key Types**

| Type | Description |
|---|---|
| `StaticPodEventSource` | Protocol: `var events: AsyncStream<StaticPodEvent>` |
| `StaticPodSource` | `StaticPodEventSource` implementation. Watches the directory via DispatchSource + 20s polling |
| `StaticPodEvent` | `.upserted(core.v1.Pod)` / `.removed(uid:)` |

Generates a stable UID from the manifest SHA-256. Accepts a fixed IP via the `kanata.io/static-pod-ip` annotation (ADR-0014 Option B). When the apiserver is available, posts a mirror pod on a best-effort basis.

**Dependencies**: `KanataCore`, `SwiftkubeModel`, `Logging`, `Yams`

---

### `ControlPlane`

**Role**: Embeds CP static pod manifests as a Resource Bundle, then renders and writes them out with actual parameters at startup.

**Key Types**

| Type | Description |
|---|---|
| `ControlPlaneStaticPods` | `materialize(into:parameters:logger:)` writes manifests to `destDir` |
| `ControlPlaneStaticPods.Parameters` | `apiserverIP`, `etcdIP`, `pkiDir`, `k8sVersion`, `etcdVersion`, `coreDNSIP`, `coreDNSConfigDir`, `coreDNSVersion` |
| `render(template:parameters:)` | Pure function for `{{TOKEN}}` substitution. Testable |

Embedded resources: `Sources/ControlPlane/Resources/control-plane/*.yaml` (etcd / kube-apiserver / kube-controller-manager / kube-scheduler).

Details: [../adr/0014-static-pods-and-self-hosted-control-plane.md](../adr/0014-static-pods-and-self-hosted-control-plane.md)

**Dependencies**: `Logging`

---

### `ClusterManager`

**Role**: Centrally manages paths and metadata per cluster. Implements F-0 (per-cluster path design) from ADR-0021.
The single source of truth for deriving configuration directories, socket paths, and ports for each cluster name.

**Key Types**

| Type | Description |
|---|---|
| `ClusterManager` | Cluster creation, deletion, and enumeration |
| `ClusterPaths` | Value type that derives all paths from a cluster name |
| `ClusterDescriptor` | Persistent cluster metadata. Holds multi-node configuration via `nodes: [NodeDescriptor]` |
| `NodeDescriptor` | Identity information for a single node (`name`, `role`, `kubeletPort`, `gatewayIP`) |
| `NodeRole` | `.controlPlane` / `.worker` |
| `ClusterConfigParser` | Parses kind-compatible YAML (`kind: Cluster`, `nodes[].role`). Unknown keys are warned and ignored |
| `ClusterConfig` | Parsed value type (`hasControlPlane: Bool`, `workerCount: Int`) |

`ClusterDescriptor` supports backward-compatible decoding; old JSON without the `nodes` field is auto-completed with a single host-node `NodeDescriptor`.

**Dependencies**: `ControlPlane`, `KanataCore`, `Logging`, `Yams`

---

## Spikes (`spikes/`)

Proof-of-concept code. Scheduled for deletion after the corresponding ADR is accepted (ADR-0007).

| Target | Description |
|---|---|
| `spike-two-shim` | Proof of concept for inter-shim communication (active: `Sources/spikes/spike-two-shim/`) |
| `spike-m23-vmnet-census` | M23 vmnet reservation model measurement (active: `Sources/spikes/spike-m23-vmnet-census/`) |

Earlier spikes (spike-s1–s5, spike-xpc-gate) have been deleted after their ADRs were accepted.
Results of each spike are recorded in `docs/spikes/`.
