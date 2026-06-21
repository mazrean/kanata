# Architecture Overview

kanata is a Swift agent that joins a macOS (Apple Silicon) host as a Kubernetes worker node.
Its defining characteristic is a 1-to-1 mapping: 1 Kubernetes Pod = 1 lightweight Linux VM (Apple Containerization framework).

---

## Component Diagram

### Single-node configuration (default when `--config` is omitted; backward-compatible)

```
  +---------------------------------------------------------------------+
  |  macOS host                                                         |
  |                                                                     |
  |  +--------------------------------------------------------------+   |
  |  |  kanata (single shipped binary)                              |   |
  |  |                                                              |   |
  |  |  KubeletServer  ---- 10250/HTTPS <-- apiserver              |   |
  |  |  NodeController -------------------> apiserver              |   |
  |  |  PodController  -------------------> apiserver              |   |
  |  |  GatewayVM      --------------- GatewayVM PodShim           |   |
  |  |  ControlPlane   -- manifest materialize                     |   |
  |  |  StaticPodSource-- fs watch                                 |   |
  |  |  VmnetSupport   -- VmnetNetwork ownership (in-process)      |   |
  |  |                                                              |   |
  |  |  +----------------------------------------------------------+   |
  |  |  |  PodHost (in-process)                                    |   |
  |  |  |  +-----------------+  +-----------------+               |   |
  |  |  |  |  PodShimService |  |  PodShimService |  ...          |   |
  |  |  |  |  (Pod A)        |  |  (Pod B)        |               |   |
  |  |  |  +--------+--------+  +--------+--------+               |   |
  |  |  |           | loopback UDS gRPC (KanataShimAPI)           |   |
  |  |  |  +--------v--------+  +--------v--------+               |   |
  |  |  |  |  Linux VM       |  |  Linux VM       |               |   |
  |  |  |  |  (Pod A)        |  |  (Pod B)        |               |   |
  |  |  |  +-----------------+  +-----------------+               |   |
  |  |  +----------------------------------------------------------+   |
  |  +--------------------------------------------------------------+   |
  |                                                                     |
  +---------------------------------------------------------------------+

  +---------------------------+
  |  CP static pods (VMs)     |
  |  kube-apiserver  (.2)     |  <-- kanata NodeController / PodController
  |  etcd            (.3)     |
  |  CoreDNS         (.4)     |
  |  kube-controller-manager  |
  |  kube-scheduler           |
  +---------------------------+
```

### Multi-node configuration (ADR-0023 / `kanata create cluster <name> --config cluster.yaml`)

Multiple logical nodes are hosted within the same cluster using a single process and a single vmnet network.

```
  run-node process (1 cluster)
  |
  +- [shared] VmnetNetworkOwner ------- 1 vmnet network (1 reservation)
  +- [shared] PodRuntimeImpl ---------- holds all node pod/gateway VMs in a shared IP pool
  +- [shared] APIServerProxy ---------- 127.0.0.1:6443 --> apiserver
  +- [shared] ControlPlaneStaticPods + StaticPodSource -- CP manifests (host node only)
  +- [shared] PKI / CSR / kubeconfig
  |
  +- [node: <host> (control-plane)]
  |     NodeController + PodController + KubeletServer(:base) + GatewayVM(.5)
  +- [node: <cluster>-worker (worker)]
  |     NodeController + PodController + KubeletServer(:base+1) + GatewayVM(.6)
  +- [node: <cluster>-worker2 (worker)]
        NodeController + PodController + KubeletServer(:base+2) + GatewayVM(.7)
```

- A single process with a single vmnet reservation still shows multiple nodes in `kubectl get nodes`.
- Nodes are distinguished by `daemonEndpoints.kubeletEndpoint.Port` (per-node port, same host IP).
- Each node has its own independent `GatewayVM` (UID=`kanata-gateway-<node>`).
- `ServiceProxyController` watches Service/EndpointSlice with a single informer and fans out nft rulesets to N GatewayVMs.
- When `--config` is omitted, single-node mode is used (backward-compatible).

Details: [../adr/0023-virtual-multi-node.md](../adr/0023-virtual-multi-node.md)

---

### IP Plan (within the vmnet subnet)

Assignment rules common to both single-node and multi-node:

| Address | Purpose |
|---|---|
| `podSubnet.1` | vmnet host bridge |
| `podSubnet.2` | kube-apiserver (static pod fixed IP) |
| `podSubnet.3` | etcd (static pod fixed IP) |
| `podSubnet.4` | CoreDNS (static pod fixed IP) |
| `podSubnet.5` | Host node GatewayVM |
| `podSubnet.6` | worker1 GatewayVM (multi-node only) |
| `podSubnet.7` | worker2 GatewayVM (multi-node only) |
| `podSubnet.(5+N)–.254` | Dynamic IP pool for regular pods |

Each pod's default route points to its node's GatewayVM IP. The GatewayVM handles ip_forward + masquerade, forwarding traffic via `podSubnet.1` (vmnet host bridge) → macOS vmnet NAT → internet.

---

## Pod Hosting: in-process PodHost

Pod VM lifecycle management is handled in-process by `PodShimService` in the `PodHost` module.
No separate process is spawned. `VZVirtualMachine`, `VmnetNetwork`, and `LinuxPod` are all
owned within the `kanata` process.

```
kanata process
  |
  +-- PodHost (in-process)
        | PodShimService (Pod A) --- VZVirtualMachine / VmnetNetwork / LinuxPod
        | PodShimService (Pod B) --- VZVirtualMachine / VmnetNetwork / LinuxPod
        +-- ...

PodRuntime <-- loopback UDS gRPC (KanataShimAPI / shim.proto) --> PodShimService
```

IPC is gRPC over a Unix Domain Socket (`PodShim` service: `shim.proto`). Loopback only.
Socket path: `/tmp/kanata-shim-<pod-uid>.sock`.

vmnet network ownership is held directly by the `VmnetSupport` module within the `kanata` process.
No external daemons or XPC are used (M23 Stage A).

Details: [../adr/0004-shim-process-per-pod.md](../adr/0004-shim-process-per-pod.md)

---

## kubelet API Data Flow

### Node Registration / Lease

```
kanata startup
  |
  +- bootstrap mode on --> ClientCSRBootstrapper
  |     connects to apiserver with bootstrap token
  |     --> submits client CSR (CN=system:node:<name>, O=system:nodes)
  |     --> obtains node client cert
  |     --> all subsequent API calls use node identity
  |
  +- NodeController.registerNode()
  |     POST /api/v1/nodes  (with virtual-kubelet taint)
  |
  +- NodeController (Lease loop)
        PUT /apis/coordination.k8s.io/v1/namespaces/kube-node-lease/leases/<node>
        (default 10s interval)
```

Node Status updates (CPU / memory allocatable, Ready condition) are performed via `RawRestClient` as raw JSON PUT
because SwiftkubeModel does not have the `declaredFeatures` field.

Details: [../adr/0013-node-identity-kubelet-bootstrap.md](../adr/0013-node-identity-kubelet-bootstrap.md)

---

### Pod reconcile

```
apiserver
  | watch /api/v1/pods?fieldSelector=spec.nodeName=<node>
  v
PodInformer (PodController)
  | ADDED / MODIFIED / DELETED events
  v
PodController.workQueue
  |
  +- validatePodSpec --> unsupported field detected --> Pod Failed + Event
  |
  +- supported Pod --> PodRuntime
        |
        +- ADDED: startPod()
        |     IP assignment --> shim spawn --> CreatePod RPC --> VM boot
        |     --> Pod status: Running
        |
        +- DELETED: stopPod()
              StopPod RPC --> shim stops the VM
```

Events from `StaticPodSource` (static Pods) also flow into the same `PodController` work queue.
Static Pods are identified by the `kanata.io/static-pod: "true"` annotation
and receive a fixed IP via the `kanata.io/static-pod-ip` annotation.

Details: [../adr/0014-static-pods-and-self-hosted-control-plane.md](../adr/0014-static-pods-and-self-hosted-control-plane.md)

---

### logs

```
kubectl logs <pod>
  | GET /containerLogs/{ns}/{pod}/{container}
  v
KubeletServer (Hummingbird HTTPS)
  |
  +- LogReader
        shim socket --> Statistics / log retrieval from PodRuntime
        (CRI log format: <run-dir>/pods/<uid>/logs/<container>.log)
```

---

### exec / attach

```
kubectl exec -it <pod> -- <cmd>
  | GET /exec/{ns}/{pod}/{container} (WebSocket v5.channel.k8s.io)
  v
KubeletServer
  | WebSocket upgrade (HummingbirdWebSocket)
  |
  +- SubjectAccessReviewer --> authorization check for nodes/proxy
  +- PeerCertCaptureTLSChannel / PeerCertCaptureHandler --> mTLS peer cert capture
  |
  +- ExecRunner
        kanata --> PodRuntime --> shim Exec RPC (streaming bidi gRPC)
        --> vminitd CreateProcess in VM --> pty / pipes
```

kanata implements only WebSocket `v5.channel.k8s.io` and does not implement SPDY.
Requires K8s 1.36+ (KEP-4006 Phase 2). Details: [../adr/0003-k8s-1.36-websocket-exec-only.md](../adr/0003-k8s-1.36-websocket-exec-only.md)

---

## Gateway VM and Service / DNS

GatewayVM handles DNAT for ClusterIP Services and cluster DNS for Pods.
In a multi-node configuration, one GatewayVM instance exists per node,
and `ServiceProxyController` fans out nft rulesets from a single informer to N GatewayVMs.

```
ServiceProxyController (shared informer)
  |
  +- ServiceInformer / EndpointSliceInformer --> apiserver watch (1 set per cluster)
  |
  +- fan-out to N GatewayVMs
        +- GatewayVM[host]    (UID=kanata-gateway-<host>,    IP=podSubnet.5)
        +- GatewayVM[worker]  (UID=kanata-gateway-<worker>,  IP=podSubnet.6)  <- multi-node only
        +- GatewayVM[worker2] (UID=kanata-gateway-<worker2>, IP=podSubnet.7)  <- multi-node only

Each GatewayVM:
  +- ProxyReconciler
  |     generates nft ruleset --> applyNftRuleset()
  |     --> shim Exec RPC --> gw container --> nft -f - --> VM root netns
  |
  +- DnsZoneReconciler  (handled by the host node GatewayVM only)
        generates hosts file --> applyDNSZone()
        --> atomic write to <runDir>/coredns/cluster.hosts
        --> synced to CoreDNS static pod VM via virtiofs --> hosts plugin auto-reload
```

The gateway VM container (`gw`) shares the VM root netns because `LinuxContainer` does not isolate the network namespace.
`execInContainer` can apply nft rules directly to the VM root netns.

GatewayVM UID is `"kanata-gateway"` in single-node mode and `"kanata-gateway-<nodeName>"` in multi-node mode.
The gateway VM's own default route points to `podSubnet.1` (vmnet host bridge).
Regular pods' default routes point to their node's GatewayVM IP; the GatewayVM handles masquerade to the internet.
If a GatewayVM stops, pod networking on that node ceases to function (an accepted trade-off for development use).

CoreDNS has been relocated from inside the GatewayVM to a CP static pod (`podSubnet.4`) since M18.
Details: [../adr/0011-gateway-vm-netns-and-control-protocol.md](../adr/0011-gateway-vm-netns-and-control-protocol.md)

---

## Static Pods and Self-Hosted Control Plane (ADR-0014)

kanata starts CP static pod manifests from a Resource Bundle by default.

```
kanata startup
  |
  +- ControlPlaneStaticPods.materialize()
  |     loads control-plane/*.yaml from Bundle.module
  |     substitutes tokens such as {{CP_APISERVER_IP}}
  |     --> writes to --cp-manifest-dir (default: ~/.kanata/static-pods)
  |
  +- StaticPodSource
        watches manifest directory --> supplies Pod events to PodController
        --> etcd / kube-apiserver / kube-controller-manager / kube-scheduler start as VMs
```

IP assignments for CP components:

| Component | Fixed IP |
|---|---|
| vmnet host bridge | `podSubnet.1` |
| kube-apiserver | `podSubnet.2` |
| etcd | `podSubnet.3` |
| CoreDNS | `podSubnet.4` |
| Host node GatewayVM | `podSubnet.5` |
| controller-manager / scheduler | Dynamic (`.8`–`.254`; shifted back by the number of worker GatewayVMs in multi-node mode) |

PKI/kubeconfig generation is handled by `e2e/cp-bootstrap.sh` (openssl dependency). Manifest generation is embedded in the binary.

---

## Pod Substrate: LinuxPod (ADR-0006)

Each Pod runs on top of Apple Containerization's `LinuxPod`.
Because `LinuxPod` has no per-container restart API, the entire VM is restarted when a container dies
(Alternative A). This matches Kubernetes semantics of "rootfs reset on restart."

Details: [../adr/0006-linuxpod-as-pod-substrate.md](../adr/0006-linuxpod-as-pod-substrate.md)

---

## vmnet and Network Ownership (ADR-0008 / M23)

vmnet's `VmnetNetwork` cannot be shared across processes.
Since M23 Stage A, the `VmnetSupport` module holds ownership directly within the `kanata` process.
No external daemons or XPC are needed.

```
kanata process
  VmnetSupport (VmnetNetworkOwner)
    VmnetNetwork ownership (vmnet framework in-process link)
      |
      +- Each PodShimService in PodHost references VmnetNetwork and passes it to the VM
```

Per cluster, vmnet reservation is just one (for the single kanata process).
Details: [../adr/0022-vmnet-ownership-in-process.md](../adr/0022-vmnet-ownership-in-process.md) (ADR-0022)
