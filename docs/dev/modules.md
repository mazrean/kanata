# Module Map

Lists the responsibilities, key types, and dependencies of each module under `Sources/`.
The authoritative source for module structure is the target definitions in `Package.swift`.

**Exported products** (importable by external packages): `KanataCore`, `VmnetSupport`, `PodHost`.
All other targets — `NodeController`, `PodController`, `PodRuntime`, `KubeletServer`, `GatewayVM`, `StaticPodSource`, `ControlPlane`, `ClusterManager`, `StorageController`, `KanataShimAPI` — are internal targets consumed only within this package.

---

## Task-Navigation Table

Quick pointer for common changes. Look up what you want to change, then go to the module/file listed.

| I want to change … | Start here |
|---|---|
| Add or change a CLI flag | `Sources/kanata/KanataCommand.swift` + `Sources/kanata/Commands/` |
| Add a subcommand (create/delete/get/kubeconfig) | `Sources/kanata/Commands/` |
| Pod lifecycle / reconcile loop | `PodController/PodController.swift` + `PodRuntime/PodRuntimeImpl.swift` |
| Fix `kubectl logs` | `KubeletServer/LogReader.swift` (read path) + `PodHost/CRILogWriter.swift` (write path) + `KanataCore/PodLogIndex.swift` (index) |
| Service / ClusterIP routing (nftables) | `GatewayVM/ServiceProxyController.swift` + `GatewayVM/ProxyReconciler.swift` |
| LoadBalancer external IP assignment | `GatewayVM/ServiceStatusReconciler.swift` + `GatewayVM/VIPAllocator.swift` |
| Host→cluster reachability / NodePort | `Sources/kanata/Proxy/HostPortProxy.swift` + `Sources/kanata/Proxy/NodePortProxy.swift` |
| PVC / StorageClass / dynamic provisioning | `StorageController/PVCProvisioner.swift` + `StorageController/StorageClassApplier.swift` |
| Metrics (kubectl top) | `KubeletServer/ResourceMetrics.swift` + `StorageController/MetricsServerApplier.swift` |
| postStart / preStop lifecycle hooks | `PodController/LifecycleRunner.swift` |
| Named port resolution (probes, hooks) | `PodController/NamedPortResolver.swift` (pod spec level) + `GatewayVM/EndpointPortResolver.swift` (Service/EndpointSlice level) |
| External DNS / host DNS resolver | `KanataCore/HostDNSResolver.swift` + `KanataCore/CoreDNSCorefile.swift` |
| Pod IPv6 address derivation | `KanataCore/IPv6Deriver.swift` |
| DNS inside pods | `GatewayVM/DnsZoneReconciler.swift` + CoreDNS static pod in `ControlPlane/Resources/` |
| Control-plane static pod manifests | `Sources/ControlPlane/` |
| Per-cluster paths / ports / subnets | `ClusterManager/ClusterRegistry.swift` + `ClusterManager/ClusterPaths.swift` |
| Node registration / Lease heartbeat | `NodeController/NodeController.swift` |

---

## Executable Targets

### `kanata`

**Role**: Entry point for the agent binary. Parses CLI flags, wires up all components, and owns the two host-side proxies that make the cluster reachable from the macOS host.

**Key Types / Entry Points**

| File | Description |
|---|---|
| `KanataCommand.swift` | `@main Kanata: AsyncParsableCommand` — top-level CLI flag definitions and component startup (also contains the `run-node` subcommand that starts the agent loop) |
| `Version.swift` | `KanataVersion.current` — used by the `--version` flag |
| `Commands/CreateCluster.swift` | `kanata create` — cluster creation flow (PKI, static pods, launchd registration, kubeconfig merge) |
| `Commands/DeleteCluster.swift` | `kanata delete` — cluster deletion and launchd deregistration |
| `Commands/GetClusters.swift` | `kanata get` — list clusters with their status |
| `Commands/Kubeconfig.swift` | `kanata kubeconfig` — print or non-destructively merge kubeconfig into `~/.kube/config` |
| `Proxy/APIServerProxy.swift` | `APIServerProxy` — TCP relay from a host port to the in-cluster apiserver via a persistent multiplexed exec tunnel (`MuxSession`), so that `kubectl` can reach the cluster. Also contains `TunnelManager` (reconnection/lifecycle) and `ConnectionGate` (concurrency limiter) |
| `Proxy/HostPortProxy.swift` | `HostPortProxy` — TCP relay from host `hostPort` entries (kind-compatible `extraPortMappings`) into pod VMs via per-connection exec tunnel |
| `Proxy/NodePortProxy.swift` | `NodePortProxy` — direct NodePort service proxy from macOS host; discovers Services/EndpointSlices and opens host-side listen sockets per nodePort |
| `Proxy/MuxSession.swift` | `MuxSession` — persistent multiplexed tunnel session used by `APIServerProxy`; replaces per-connection exec |
| `Proxy/MuxFrame.swift` | `MuxFrame` — binary frame encoding/decoding for the mux tunnel protocol |
| `Proxy/MuxStream.swift` | `MuxStream` — individual bidirectional stream within a `MuxSession` |

**Dependent modules**: `KanataCore`, `NodeController`, `PodController`, `PodRuntime`, `KubeletServer`, `GatewayVM`, `StaticPodSource`, `ControlPlane`, `ClusterManager`, `StorageController`

---

## Libraries

### `KanataCore`

**Role**: Core types and utilities shared across all other modules. Includes logging initialization, agent-wide configuration, a low-level HTTP client, exec abstractions, metrics interfaces, and control-plane health polling.

**Key Types**

| Type | Description |
|---|---|
| `KanataConfig` | Agent-wide startup configuration (`nodeName`, `kubeconfigPath`, `kubeletPort`, `staticPodPath`, etc.) |
| `RawRestClient` | Raw HTTP/JSON access to the apiserver. Supports raw JSON PUT without being constrained to SwiftkubeModel types |
| `PodLogIndex` | Index mapping Pod UID to log file paths |
| `PortForwardIndex` | Port-forward session management |
| `ImageRefUtils` | OCI image reference normalization |
| `NetworkUtils` | Host IP address retrieval |
| `clientCSRBootstrap(…)` | Bootstrap token → node client cert acquisition flow (ADR-0013) |
| `ControlPlaneHealthClient` | Polls static pod readiness via the apiserver — used during `kanata create` to wait for the control plane to come up |
| `ControlPlaneReadiness` | Polls each control-plane component endpoint and reports structured `ReadinessResult` |
| `ExecRunner` / `ExecSession` | Protocol abstractions for streaming exec into a pod VM |
| `MetricsProvider` | Protocol for supplying `PodContainerMetrics` / `NodeMetricsSnapshot` to `KubeletServer` |
| `HostDNSResolver` | Discovers macOS host DNS servers via SCDynamicStore; filters loopback/IPv6/cluster-internal addresses; adds public fallback (1.1.1.1, 8.8.8.8) |
| `CoreDNSCorefile` | Generates CoreDNS Corefile content: cluster.local authoritative zone + external forward zone |
| `IPv6Deriver` | Derives IPv6 ULA addresses for pod VMs from their IPv4 addresses |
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

**Role**: Manages ownership of a vmnet framework `VmnetNetwork` in-process. The vmnet network is held directly within the `kanata` process; no external daemon is required. See [ADR-0022](../adr/0022-vmnet-pod-host-consolidation.md).

**Key Types**

| Type | Description |
|---|---|
| `VmnetNetworkOwner` | Lifecycle management for `VmnetNetwork` |

**Dependencies**: `vmnet` (linker framework)

---

### `PodHost`

**Role**: Manages one `PodShimService` per Pod in-process. Owns `VZVirtualMachine`, `VmnetNetwork`, and `LinuxPod` for the lifetime of a pod. Socket path: `/tmp/kanata-shim-<pod-uid>.sock` (loopback UDS gRPC).

**Key Types**

| Type | Description |
|---|---|
| `PodShimService` | `PodShim` gRPC service implementation (`CreatePod`, `Status`, `StopPod`, `Exec`, `Statistics`) |
| `CRILogWriter` | Writes container logs in CRI log format (`<ts> <stream> <flags> <msg>`) |

**Dependencies**: `KanataCore`, `KanataShimAPI`, `VmnetSupport`, `Containerization`, `ContainerizationOCI`, `ContainerizationExtras`, `GRPCCore`

---

### `NodeController`

**Role**: Handles Kubernetes Node object registration, Lease renewal, and NodeStatus PUT. In a multi-node configuration, N instances are launched — one per `NodeDescriptor`. Each instance holds the `nodeName`, `kubeletPort`, `gatewayIP`, and role label of its own node.

**Key Types**

| Type | Description |
|---|---|
| `NodeController` | Node registration loop and Lease heartbeat. Abstracted via `K8sNodeClient` / `K8sLeaseClient` protocols for testability |
| `K8sNodeClient` | `getNode` / `createNode` protocol (production: `KubernetesClient` adapter) |
| `K8sLeaseClient` | `getLease` / `createLease` / `updateLease` protocol |

NodeStatus raw JSON PUT is performed via `RawRestClient` (because SwiftkubeModel does not have the `declaredFeatures` field).

**Dependencies**: `KanataCore`, `SwiftkubeClient`, `SwiftkubeModel`, `Logging`

---

### `PodController`

**Role**: Receives Pod watch events from the apiserver and manages start/delete instructions to `PodRuntime`, Pod status updates, and Kubernetes Event emission. In a multi-node configuration, N instances are launched — one per `NodeDescriptor`, filtering by `spec.nodeName`. Each instance passes its node's `NodeNetworkContext` (`gatewayIP`, `gatewayUID`) to `PodRuntime` at `startPod` time, configuring the pod's default route and gateway association.

**Key Types**

| Type | Description |
|---|---|
| `PodController` | Main actor. Executes reconcile driven by a work queue |
| `PodInformer` | Wraps the apiserver Pod watch stream and supplies `ADDED/MODIFIED/DELETED` events |
| `ProbeRunner` | Executes liveness / readiness / startup probes |
| `LifecycleRunner` | Executes postStart and preStop container lifecycle hooks (exec and httpGet types) |
| `NamedPortResolver` | Resolves named containerPort references (string names like "http") to numeric port numbers for probes and lifecycle hooks |
| `PodController+LogIndex` | Extension: log file index management for CRI log paths |
| `PodController+Testing` | Extension: test helper utilities for PodController |
| `Resolver` | Pod DNS resolution (resolv.conf generation) |
| `TokenManager` | ServiceAccount token rotation management |

Accepts a source conforming to `StaticPodEventSource` (= `StaticPodSource`) via DI, and processes it in the same work queue as the apiserver watch.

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

On startup, also detects and cleans up orphaned socket/PID files. `recoverPods` reconnects to existing in-process shim services after a kanata restart.

**Dependencies**: `KanataCore`, `KanataShimAPI`, `PodHost`, `VmnetSupport`, `Containerization`, `GRPCCore`, `GRPCNIOTransportHTTP2`, `GRPCProtobuf`, `Logging`

---

### `KubeletServer`

**Role**: kubelet-compatible HTTPS server. Accepts connections from the apiserver and `kubectl`. In a multi-node configuration, N instances each listen on separate ports — one per `NodeDescriptor`.

**Key Types**

| Type | Description |
|---|---|
| `KubeletServer` | Hummingbird-based HTTPS server actor. Manages routing and TLS configuration |
| `KubeletServerConfig` | Configuration for bind address, port, certificate IP, etc. |
| `KubeletRequestContext` | Hummingbird `RequestContext` carrying the authenticated principal and per-request logger |
| `KubeletAuth` | Internal auth policy enforcement — combines `TokenAuthenticator` and `SubjectAccessReviewer` results into an `AuthDecision` |
| `CSRManager` | kubelet-serving CSR submission, retrieval, and rotation |
| `ServingCertHolder` | Hot-swap management of TLS serving certificates |
| `PeerCertCaptureTLSChannel` / `PeerCertCaptureHandler` | mTLS peer cert capture (ADR-0013) |
| `SubjectAccessReviewer` | Authorization check for exec/logs (via SAR, resource=`nodes/proxy`) |
| `TokenAuthenticator` | Bearer token authentication (TokenReview API) |
| `AttachBridge` / `PortForwardBridge` | WebSocket ↔ shim connection bridge for attach / portforward |
| `WebSocketCodec` | `v5.channel.k8s.io` WebSocket codec |
| `SPDYFramer` | SPDY/3.1 framer for `kubectl port-forward` (SYN_STREAM, SYN_REPLY, DATA frames, zlib header decompression) |
| `LogReader` | CRI log file reader (supports follow mode) |
| `CRILogParser` | Parses CRI log format lines into `CRILogEntry` values; also defines `ContainerLogsQuery` / `ContainerLogsFilter` used by `LogReader` |
| `ResourceMetrics` | Collects resource usage metrics for nodes and pods (used by the metrics endpoint) |

**Dependencies**: `KanataCore`, `Hummingbird`, `HummingbirdTLS`, `HummingbirdWebSocket`, `NIOExtras`, `Logging`

---

### `GatewayVM`

**Role**: Manages the gateway VM and provides the control plane for Service routing, LoadBalancer VIP assignment, and DNS. In a multi-node configuration, each node has an independent `GatewayVM` instance.

**Key Types**

| Type | Description |
|---|---|
| `GatewayControl` | Protocol: `ensureRunning`, `applyNftRuleset`, `applyDNSZone` |
| `GatewayVM` | `GatewayControl` implementation actor. Manages the gateway pseudo-Pod shim; UID, IP, and socket are independent per node |
| `ServiceInformer` | Informer that watches Services from the apiserver |
| `EndpointSliceInformer` | Informer that watches EndpointSlices from the apiserver |
| `ServiceProxyController` | Receives Service/EndpointSlice changes and fans out to N GatewayVMs via `ProxyReconciler` / `DnsZoneReconciler` / `ServiceStatusReconciler` |
| `ProxyReconciler` | Generates nft rulesets and applies them via `GatewayControl.applyNftRuleset` |
| `DnsZoneReconciler` | Generates a hosts-file-format DNS zone and applies it via `GatewayControl.applyDNSZone` |
| `ServiceStatusReconciler` | Allocates a LoadBalancer VIP from `VIPAllocator` and PATCHes `service.status.loadBalancer.ingress` on the apiserver |
| `VIPAllocator` | Manages the VIP pool (`vipStart`–`vipEnd`); tracks allocated VIPs; held inside `ServiceStatusReconciler`'s actor isolation |
| `EndpointPortResolver` | Resolves named ports in EndpointSlice to numeric ports; used by ProxyReconciler for service routing with named targetPort |
| `RawEndpointSlice` | Parses EndpointSlice fields not present in SwiftkubeModel from raw JSON |

The gateway pseudo-Pod UID is `"kanata-gateway"` in single-node mode, and `"kanata-gateway-<nodeName>"` in multi-node mode. Pod IPs are assigned per node as `podSubnet.5` / `.6` / `.7` / …. The gateway VM's own default route points to `podSubnet.1` (vmnet host bridge). Regular pods' default routes point to their node's GatewayVM IP; the GatewayVM handles masquerade to the internet.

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

Generates a stable UID from the manifest SHA-256. Accepts a fixed IP via the `kanata.io/static-pod-ip` annotation (ADR-0014). When the apiserver is available, posts a mirror pod on a best-effort basis.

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

Embedded resources: `Sources/ControlPlane/Resources/control-plane/*.yaml` (etcd / kube-apiserver / kube-controller-manager / kube-scheduler / CoreDNS).

Details: [../adr/0014-static-pods-and-self-hosted-control-plane.md](../adr/0014-static-pods-and-self-hosted-control-plane.md)

**Dependencies**: `Logging`, `X509` (swift-certificates), `_CryptoExtras` (swift-crypto), `Yams`

---

### `ClusterManager`

**Role**: Centrally manages paths and metadata per cluster. Single source of truth for deriving configuration directories, socket paths, ports, and subnets for each cluster name. Also manages launchd job registration and artifact/binary path resolution. See [ADR-0021](../adr/0021-multi-cluster.md).

**Key Types**

| Type | Description |
|---|---|
| `ClusterRegistry` | Central actor: cluster creation, deletion, and enumeration. Exclusive access enforced by actor isolation |
| `ClusterPaths` | Value type that derives all file-system paths from a cluster name |
| `ClusterDescriptor` | Persistent cluster metadata. Holds multi-node configuration via `nodes: [NodeDescriptor]` |
| `NodeDescriptor` | Identity information for a single node (`name`, `role`, `kubeletPort`, `gatewayIP`) |
| `NodeRole` | `.controlPlane` / `.worker` |
| `ClusterStatus` | Cluster lifecycle state (encoded in `ClusterDescriptor`) |
| `ClusterConfigParser` | Parses kind-compatible YAML (`kind: Cluster`, `nodes[].role`). Unknown keys are warned and ignored |
| `ClusterConfig` | Parsed value type (`hasControlPlane: Bool`, `workerCount: Int`) |
| `ArtifactPaths` / `ResolvedArtifactPaths` | Resolves paths for kernel, rootfs, and gateway images from brew or an override directory |
| `ExecutableResolver` | Locates helper binaries (e.g. `kanata-netd`) via PATH or brew prefix |
| `GwImagePathResolver` | Resolves the gateway VM OCI image path |
| `ProbePathResolver` | Resolves the kanata-probe binary path for injection into pod VMs |
| `ExtraPortMapping` | Value type for host↔pod port mapping entries (from kind-compatible YAML) |
| `LaunchdManager` | Registers / deregisters / queries `io.kanata.*` launchd jobs |
| `LaunchdJobStatus` | Launchd job state enum |
| `SubnetAllocator` | Allocates per-cluster pod subnets from the reserved range (pure, stateless) |
| `KubeletPortAllocator` | Allocates per-node kubelet listen ports from the reserved range (pure, stateless) |

`ClusterDescriptor` supports backward-compatible decoding: old JSON without the `nodes` field is auto-completed with a single host-node `NodeDescriptor`.

**Dependencies**: `ControlPlane`, `KanataCore`, `Logging`, `Yams`

---

### `StorageController`

**Role**: Manages Kubernetes storage infrastructure: default StorageClass creation, dynamic PVC provisioning via host-path, metrics-server Deployment application, and etcd descriptive PV/PVC objects. Runs as a shared component across all nodes in a cluster.

**Key Types**

| Type | Description |
|---|---|
| `StorageClassApplier` | Creates the default `standard` StorageClass with provisioner `kanata.io/host-path` |
| `PVCProvisioner` | Watches PVC events and dynamically provisions host-path PersistentVolumes under `<stateDir>/storage/` |
| `PVCInformer` | Informer that watches PersistentVolumeClaim events from the apiserver |
| `MetricsServerApplier` | Deploys the metrics-server Deployment and related RBAC into the cluster |
| `EtcdDescriptiveObjectsApplier` | Creates display-purpose PV/PVC objects for etcd's hostPath volume (etcd uses direct hostPath, not PVC, to avoid circular dependency) |

**Dependencies**: `KanataCore`, `SwiftkubeClient`, `SwiftkubeModel`, `Logging`

---

## Spikes (`Sources/spikes/`)

Proof-of-concept code kept for reference until the corresponding ADR is accepted (ADR-0007). Newcomers can ignore these; they are not part of the production code path.

| Target | Description |
|---|---|
| `spike-two-shim` | Proof of concept for inter-shim communication |
| `spike-m23-vmnet-census` | vmnet reservation model measurement used to validate the in-process vmnet ownership approach (see [ADR-0022](../adr/0022-vmnet-pod-host-consolidation.md)) |
| `SpikeSupport` | Shared helper library used by spike executables |

Earlier spikes (spike-s1–s5, spike-xpc-gate) have been deleted after their ADRs were accepted. Results of each spike are recorded in `docs/spikes/`.
