# Glossary

Project-specific terms you will encounter while reading kanata's code and documentation.
Entries are roughly alphabetical. Each entry links to the ADR or document that goes deeper.

---

**API server proxy**
A loopback TCP proxy (`APIServerProxy`) that forwards `127.0.0.1:6443` on the macOS host to the kube-apiserver static pod VM (`podSubnet.2:6443`). Allows `kubectl` and kanata itself to reach the self-hosted apiserver without knowing the VM's IP directly.

---

**Bootstrap CSR / node identity**
The flow by which kanata establishes its kubelet identity before registering as a node.
kanata presents a bootstrap token, submits a client CSR (`CN=system:node:<name>`, `O=system:nodes`, signer `kubernetes.io/kube-apiserver-client-kubelet`), obtains a node client certificate, and uses that certificate for all subsequent apiserver calls.
Without this, the Node Authorizer and kubelet-csr-approver reject requests.
Details: [../adr/0013-node-identity-kubelet-bootstrap.md](../adr/0013-node-identity-kubelet-bootstrap.md)

---

**ClusterDescriptor**
The persistent metadata record for one cluster, stored at `~/.kanata/clusters/<name>/cluster.json`.
Fields include cluster name, vmnet subnet, kubelet port, kubectl context name, and the list of `NodeDescriptor`s (for multi-node clusters).
`ClusterDescriptor` is the source of truth for all per-cluster runtime parameters; no other module hard-codes these values.
See `Sources/ClusterManager/ClusterDescriptor.swift`.

---

**ClusterRegistry**
A Swift actor in `Sources/ClusterManager/` that reads, writes, and enumerates `ClusterDescriptor` JSON files under `~/.kanata/clusters/`.
It is the only place that lists or mutates cluster metadata; all create/delete operations go through it.
Details: [../adr/0021-multi-cluster.md](../adr/0021-multi-cluster.md)

---

**cluster vs. node (multi-node)**
In kanata, a *cluster* is an independent process (`io.kanata.kanata.<name>`) managing a complete self-hosted Kubernetes control plane and one or more virtual worker nodes, all sharing a single vmnet network.
A *node* is a logical Kubernetes node identity within that cluster — represented by a `NodeDescriptor` and backed by its own `KubeletServer` port, `NodeController`, `PodController`, and `GatewayVM`.
The multi-node feature lets a single cluster process host N nodes, configured via kind-compatible YAML (`kanata create cluster dev --config cluster.yaml`).
Details: [../adr/0023-virtual-multi-node.md](../adr/0023-virtual-multi-node.md)

---

**CRI log format**
The log file format used by the Container Runtime Interface specification.
kanata writes container stdout/stderr as `<timestamp> <stream> <flags> <message>` lines (e.g. `2026-06-21T00:00:00.000000000Z stdout F hello\n`).
Files are stored at `<run-dir>/pods/<uid>/logs/<container>.log` — by default `~/.kanata/clusters/<name>/run/pods/<uid>/logs/<container>.log` — and served by `LogReader` in `KubeletServer`.

---

**CSR** — see *Bootstrap CSR / node identity* (client CSR) and `KubeletServer` (serving CSR).

---

**GatewayVM**
A special Linux VM that acts as the network gateway for all pod VMs on a node.
It runs an nftables ruleset for ClusterIP DNAT, handles masquerade for internet egress, and manages the cluster DNS zone (written via virtiofs to CoreDNS).
In multi-node clusters each node has its own independent `GatewayVM` instance; `ServiceProxyController` fans out nft rulesets to all of them from a single informer.
The gateway VM uses a custom NAT-enabled kernel (`linux-6.18.5-kanata-nat`) because the kata prebuilt kernel has `CONFIG_NF_NAT` disabled.
IP: `podSubnet.5` (host node), `.6` (worker 1), `.7` (worker 2).
See `Sources/GatewayVM/`; details: [../adr/0005-gateway-vm-networking.md](../adr/0005-gateway-vm-networking.md), [../adr/0011-gateway-vm-netns-and-control-protocol.md](../adr/0011-gateway-vm-netns-and-control-protocol.md)

---

**gw container**
The single Linux container running inside the GatewayVM.
`LinuxContainer` does not isolate the network namespace, so the `gw` container shares the VM's root netns.
`execInContainer` can therefore apply nft rules and write DNS zone files directly into the VM root netns without an additional network hop.

---

**HostPortProxy** — see *NodePort proxy*.

---

**informer / reconciler**
kanata uses the Kubernetes informer pattern: a long-running watch stream on the apiserver feeds events (`ADDED` / `MODIFIED` / `DELETED`) into a work queue, and a reconciler processes them idempotently.
Key informers: `PodInformer` (watches pods by `spec.nodeName`), `ServiceInformer`, `EndpointSliceInformer`.
Reconcilers: `NodeController` (node registration + lease), `PodController` (pod lifecycle), `ProxyReconciler` (nft rules), `DnsZoneReconciler` (CoreDNS hosts file).

---

**KanataShimAPI**
The in-process IPC contract between `PodRuntime` and `PodHost`.
Defined in `shim.proto` and implemented as hand-written Swift stubs in `Sources/KanataShimAPI/`.
Communication is gRPC over a Unix Domain Socket at `/tmp/kanata-shim-<pod-uid>.sock` (loopback only).
Service RPCs: `CreatePod`, `StopPod`, `Status`, `Statistics`, `Exec` (bidi streaming).

---

**KubeletServer**
The HTTPS server that makes kanata look like a kubelet to the Kubernetes control plane.
Built on Hummingbird, it serves the subset of the kubelet API that kanata supports: logs, exec (WebSocket v5 only), attach, port-forward, and resource metrics.
In multi-node clusters, N instances listen on separate ports per node.
See `Sources/KubeletServer/`.
Details: [../adr/0003-k8s-1.36-websocket-exec-only.md](../adr/0003-k8s-1.36-websocket-exec-only.md), [../adr/0012-kubelet-serving-csr-and-sar.md](../adr/0012-kubelet-serving-csr-and-sar.md)

---

**LinuxPod**
The Apple Containerization framework type (`Containerization.LinuxPod`) that represents one lightweight Linux VM.
Each Kubernetes Pod maps to exactly one `LinuxPod` instance owned by `PodShimService`.
Because `LinuxPod` has no per-container restart API, the entire VM is restarted when any container exits — matching Kubernetes semantics for `rootfs` reset on restart.
Details: [../adr/0006-linuxpod-as-pod-substrate.md](../adr/0006-linuxpod-as-pod-substrate.md)

---

**NodeDescriptor**
A value type inside `ClusterDescriptor` that describes a single logical node: its name, role (`.controlPlane` / `.worker`), kubelet port, and gateway IP.
In single-node mode a cluster has one `NodeDescriptor` (the host node).
In multi-node mode additional worker `NodeDescriptor`s are added, each with a distinct kubelet port and GatewayVM IP.
See `Sources/ClusterManager/ClusterDescriptor.swift`.

---

**NodePort proxy (HostPortProxy)**
The mechanism that makes Kubernetes `NodePort` Services reachable from the macOS host.
kanata uses nftables rules on the GatewayVM with `fib daddr type local` matching (equivalent to kube-proxy LOCAL mode) so that traffic to `nodePort` from outside the pod network hits the GatewayVM DNAT rules without being intercepted by pod-local listeners.
Details: [../adr/0024-ingress.md](../adr/0024-ingress.md)

---

**pod-host consolidation**
The architectural decision (ADR-0022) to move all VM lifecycle management into the single `kanata` process rather than spawning one separate OS process per pod.
This reduces vmnet reservations from `O(pods)` to one per cluster, enabling multiple simultaneous clusters without hitting the macOS vmnet reservation limit of 32.
In practice: `PodShimService` runs in-process inside `PodHost`, and `VmnetSupport` holds the `VmnetNetwork` directly within the `kanata` process.
Details: [../adr/0022-vmnet-pod-host-consolidation.md](../adr/0022-vmnet-pod-host-consolidation.md)

---

**PodHost**
The `Sources/PodHost/` module that manages one `PodShimService` instance per Pod, in-process.
Owns `VZVirtualMachine`, `VmnetNetwork`, and `LinuxPod` for every pod on the node.
Communicates with `PodRuntime` via loopback UDS gRPC (`KanataShimAPI`).

---

**PodShimService** (also called "shim")
The per-pod gRPC service implementation inside `PodHost`.
Implements the `PodShim` gRPC service: `CreatePod`, `StopPod`, `Status`, `Statistics`, `Exec`.
One `PodShimService` per running Pod; all run in the same `kanata` process.
The word "shim" in the codebase always refers to this in-process service, not a separate process.

---

**run-node**
An internal subcommand (`kanata run-node --cluster <name>`) invoked by launchd to start the long-running cluster agent.
It is hidden from `kanata --help` and should not be called directly by users or scripts.
When you see `run-node` in code or ADRs, it refers to this launchd-managed process — the actual kanata agent for a cluster.
Details: [../adr/0021-multi-cluster.md](../adr/0021-multi-cluster.md)

---

**self-host mode (self-hosted control plane)**
The mode in which kanata starts and manages its own Kubernetes control plane (etcd, kube-apiserver, kube-controller-manager, kube-scheduler, CoreDNS) as static pods, rather than connecting to an externally provided cluster.
This is the default when you use `kanata create cluster`.
CP component manifests are embedded in the `kanata` binary as a Resource Bundle and written to disk at startup by `ControlPlaneStaticPods.materialize()`.
Details: [../adr/0014-static-pods-and-self-hosted-control-plane.md](../adr/0014-static-pods-and-self-hosted-control-plane.md)

---

**static pod**
A Pod defined by a YAML manifest file in a watched directory (`--cp-manifest-dir`, default `~/.kanata/clusters/<name>/static-pods/`) rather than by the Kubernetes apiserver.
`StaticPodSource` watches this directory and injects pod events directly into `PodController`'s work queue, bypassing the apiserver.
Static pods used for the CP components carry the annotation `kanata.io/static-pod: "true"` and receive a fixed IP via `kanata.io/static-pod-ip`.
See `Sources/StaticPodSource/`.

---

**VIP / LoadBalancer**
A virtual IP within the `podSubnet` (range `podSubnet.200`–`.250`) assigned to `type=LoadBalancer` Services by `ServiceStatusReconciler`.
The GatewayVM adds the VIP to its network interface (`ip addr add`) and answers ARP for it, making the VIP reachable from pods on any node via the existing nftables DNAT fan-out.
Details: [../adr/0024-ingress.md](../adr/0024-ingress.md)

---

**virtual-kubelet taint**
A taint applied to every kanata node at registration time: `key=type, value=virtual-kubelet, effect=NoSchedule`.
Workloads that should run on kanata must tolerate this taint and use `nodeSelector: type: virtual-kubelet`.
Without the toleration, the Kubernetes scheduler assigns the pod to a real kubelet (e.g. a kind node), which produces a false pass in testing.
See the e2e gotcha note in [build-and-test.md](build-and-test.md) and `NodeController.registerNode()`.

---

**vmnet / VmnetNetwork**
The macOS vmnet framework provides a Layer-2 virtual network shared among VMs started by the same process.
kanata holds one `VmnetNetwork` (a single vmnet reservation) per cluster.
All pod VMs and the GatewayVM attach to this shared network so that pod-to-pod and pod-to-gateway traffic stays within the same L2 segment.
The host IP on this network is `podSubnet.1` (vmnet bridge).
The hard limit for concurrent `vmnet_network_create` calls host-wide is 32; pod-host consolidation (ADR-0022) keeps kanata at one reservation per cluster.
See `Sources/VmnetSupport/`; details: [../adr/0008-network-ownership.md](../adr/0008-network-ownership.md), [../adr/0022-vmnet-pod-host-consolidation.md](../adr/0022-vmnet-pod-host-consolidation.md)
