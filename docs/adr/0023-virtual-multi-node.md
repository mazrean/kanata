# ADR-0023 — Virtual Multi-Node (Multiple Logical Nodes Within a Single Cluster, kind-Compatible YAML)

- Status: Accepted (2026-06-21 implementation complete, build green, unit tests green / real-hardware e2e gate pending)
- Date: 2026-06-20
- Deciders: mazrean
- Related: ADR-0021 (multi-cluster), ADR-0022 (vmnet pod-host consolidation), ADR-0011 (gateway netns)

## Context

ADR-0021 implemented "1 cluster = 1 independent process, **1 cluster = 1 node (v1)**" and
deferred multi-node support with a "design that does not foreclose the future" approach. ADR-0022 established
"1 cluster = 1 pod-host process owns a single vmnet network, consolidating all pod VMs under it."

Goal: **stand up multiple virtual nodes within a single cluster, declarable via YAML as with kind**.

```yaml
# cluster.yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane    # implicit host CP (may be omitted)
  - role: worker
  - role: worker
```

```
kanata create cluster dev --config cluster.yaml
kubectl --context kanata-dev get nodes
# NAME            STATUS   ROLES           AGE
# <host>          Ready    control-plane   1m
# dev-worker      Ready    <none>          1m
# dev-worker2     Ready    <none>          1m
```

### Constraints Uniquely Determine the Design (vmnet)

The `VZVmnetNetworkDeviceAttachment` constraint that "only the **creating process** can use the network" (ADR-0022)
and the reservation limit of 32 mean:

- **Sharing L2 across nodes for inter-pod communication requires the same process and the same vmnet network.**
- Therefore virtual nodes **cannot be placed in separate processes**. Separate processes would (a) break cross-node
  pod-to-pod communication, and (b) consume vmnet reservations per node, negating the gains of ADR-0022. **Rejected.**

→ **Virtual nodes are implemented as "logical identities within a single process."** The physical infrastructure
(vmnet, VM hosting) is shared within a cluster, and N node stacks are layered on top.

### The Foundation Is Already in Place

- `NodeController` already advertises `Node.status.daemonEndpoints.kubeletEndpoint.Port`
  (`NodeController.swift:358`). By advertising a **distinct port per node**, the apiserver can
  distinguish and reach each kubelet via the same host IP.
- ADR-0022 already implements attaching N VMs to a single `vmnet_network_ref`
  (`PodRuntimeImpl` owns the network, shares `NATNetworkInterface(reference:)`).
- `ClusterPaths` is the single source for path derivation; `ClusterDescriptor`/`ClusterRegistry` are the single source for persistence.

## Decision

### D-1. Topology: Implicit Host CP + N Workers

- The **host node** always exists (today's behavior). It hosts CP static pods
  (apiserver/etcd/cm/scheduler/coredns) and registers as a Node with `role: control-plane`.
  In v1 it remains schedulable (same as today).
- Each `role: worker` entry in the YAML's `nodes:` list adds **one additional worker virtual node**.
  A worker does not host CP static pods; it only runs user pods scheduled onto it and its own GatewayVM.
- At most **one** `role: control-plane` entry is accepted; it always maps to the host node (implicit).
  Multi-CP (HA) is out of scope for v1.
- When `--config` is omitted: **1 node (host only)** — exactly today's behavior. Backward-compatible.

### D-2. YAML Schema: kind-Compatible (Minimal Subset)

Accepted keys (v1):

| Key | Value | v1 handling |
|---|---|---|
| `kind` | `Cluster` | Validation only (mismatch is an error) |
| `apiVersion` | `kind.x-k8s.io/v1alpha4` | Validation only (loosely accepted) |
| `name` | string | If present, does not override the `create cluster <name>` argument (argument wins; v1 ignores or validates consistency) |
| `nodes[].role` | `control-plane` \| `worker` | Required. v1 accepts only these two values |

**Fields ignored in v1** (future extensions, not parse errors):
`nodes[].labels`, `nodes[].kubeadmConfigPatches`, `nodes[].extraMounts`, `nodes[].extraPortMappings`,
`networking.*`, etc. Unknown keys are **logged as a warning and ignored** (prioritizing the experience of
pasting a kind config as-is).

Node names are not accepted from YAML (v1). Auto-naming follows kind conventions (D-3).

### D-3. Node Naming, Port, and IP Assignment Rules

- **Node name**:
  - control-plane (host) = same as today's `--node-name` (default: hostname).
  - worker = kind-style `<cluster>-worker`, `<cluster>-worker2`, `<cluster>-worker3`, ...
- **kubelet port**: The cluster's base port (`ClusterDescriptor.kubeletPort`) goes to control-plane;
  workers get base+1, base+2, ... assigned **per node**. All nodes listen on distinct ports on the same host.
  Each node advertises its port via `daemonEndpoints.kubeletEndpoint.Port`.
  - Port exhaustion avoidance: the port band consumed by one cluster is `[base, base+nodeCount)`;
    `KubeletPortAllocator`'s inter-cluster allocation is updated to work in this band-sized unit (see F-2 below).
- **IP plan** (within a single /24, single network):
  - `.1` host bridge / `.2` apiserver / `.3` etcd / `.4` coredns (unchanged).
  - `.5` onward — **one gateway IP per node**: host gw=`.5`, worker gw=`.6`, `.7`, ...
  - Pod pool: `.(5+nodeCount) ~ .254` as a **shared pool**. No splitting needed since L2 is shared.
    Which node a pod belongs to is determined logically (scheduling), not by IP range.
  - Each pod's **default route / DNS points to its own node's gateway IP** (D-5).

### D-4. Component Model: Shared Infrastructure + Per-Node Stack

Split the run-node process into **"cluster-shared services"** and **"per-node services"**.

```
run-node process (1 cluster)
├─ [shared] VmnetNetworkOwner            ... owns 1 network (1 reservation)
├─ [shared] PodRuntimeImpl (VM base)     ... shared IP pool holding pod/gateway VMs for all nodes
├─ [shared] APIServerProxy               ... 127.0.0.1:6443 → apiserver
├─ [shared] ControlPlaneStaticPods + StaticPodSource ... CP manifests (host node only)
├─ [shared] PKI / CSR / kubeconfig
│
├─ [node: host(control-plane)] NodeController + PodController + KubeletServer(:base) + GatewayVM(.5)
├─ [node: worker1]              NodeController + PodController + KubeletServer(:base+1) + GatewayVM(.6)
└─ [node: worker2]              NodeController + PodController + KubeletServer(:base+2) + GatewayVM(.7)
```

- **PodRuntimeImpl is a single instance** (shared VM infrastructure). It owns vmnet, the IP pool, and VM lifecycle.
  The assumption of a single fixed gateway UID `kanata-gateway` is removed; the implementation is generalized to
  handle **an arbitrary number of gateway UIDs (`kanata-gateway-<node>`)** (`gatewaySocketPath()` / `runningShims`).
- **NodeController / PodController / KubeletServer / GatewayVM are N instances per node.**
  Each carries its own nodeName / kubeletPort / gateway IP / coreDNS scope.
- **Logger labels** include the node identifier so logs from N instances do not intermix.

### D-5. Gateway: One per Node (User Requirement: "Multiple GatewayVMs in One Cluster")

- Each virtual node has one GatewayVM. UID=`kanata-gateway-<node>`, IP=D-3 assignment,
  socket=`<runDir>/<uid>.sock` (automatically isolated by UID). The VM's netns has its own nft applied.
- **Pod → gateway binding (proven in N-0, frozen 2026-06-21)**:
  `NATNetworkInterface.ipv4Gateway` is the destination of the guest VM's default route
  (containerization `routeAddDefault`). Currently `PodShimService.bootVM` hardcodes this to
  `subnetBase.1` (vmnet host bridge), so pod traffic destined for ClusterIP/DNS
  **passes through the gateway VM (`.5`) nft prerouting without being matched**.
  → **Corrected design**: each pod's `ipv4Gateway` is set to its **own node's gateway VM IP** (`.5`/`.6`/`.7`).
  This makes the pod's default route point at the gateway VM; ClusterIP traffic is DNAT'd in prerouting,
  and all other traffic exits via ip_forward + masquerade to `.1` → macOS vmnet NAT → internet.
  The gateway VM **itself** keeps `ipv4Gateway` at `.1` (to avoid pointing at itself and looping).
  `pod.uid == gatewayUID` is used to distinguish: when starting a gateway VM use `owner.actualGateway` (`.1`),
  when starting a regular pod use `nodeContext.gatewayIP` passed via `VmnetSource.injected.gateway:`.
  **resolv.conf is not changed** (nameserver remains clusterDNS `10.96.0.10`; DNS also reaches the
  gateway VM via the above route and is DNAT'd).
  - Node context type (frozen): `struct NodeNetworkContext { let gatewayIP: String; let gatewayUID: String }`.
    `PodController-i` passes it via `startPod(pod:nodeContext:)` (N-4 is the receiver, N-7 is the sender, N-10 reflects it in bootVM).
  - **Important implication**: this change makes the gateway VM a **required path** for pod network egress
    (currently pods can reach the internet via `.1` even without a gateway). This is a behavioral change
    and also **fixes a latent bug in the single-node ClusterIP path** (correcting it so that even nodes=1
    the host gateway `.5` is used).
    Detailed analysis: `docs/design/multi-node-pod-gateway-routing.md`.
- **Service/DNS control plane**: v1 uses a **single cluster-level `ServiceProxyController`** that watches
  Service/EndpointSlice with one set of informers, then **fan-outs** the generated nft ruleset to **N gateways**.
  CoreDNS remains a single CP static pod (`.4`). `DnsZoneReconciler`'s cluster.hosts output happens once per cluster.
  (Per-node independent kube-proxy is a future option; v1 uses the fan-out approach to keep watch load low.)

### D-6. launchd / Process Boundary Unchanged

- **1 cluster = 1 launchd job = 1 run-node process** (same as ADR-0021/0022).
  Multi-node does not add processes. There is one plist. `LaunchdManager`'s plist generation is essentially unchanged.
- Worker count and node configuration are stored in `ClusterDescriptor` (cluster.json) and read at run-node startup.
  ProgramArguments in the plist are not changed (following ADR-0021 §D-1: per-cluster values come from the descriptor).

### D-7. ClusterDescriptor Extension

Add a **node array** to `ClusterDescriptor`. Extend `Codable` with defaults for backward compatibility.

```swift
public struct NodeDescriptor: Codable, Sendable {
    public var name: String        // "<host>" or "<cluster>-worker"...
    public var role: NodeRole      // .controlPlane | .worker
    public var kubeletPort: Int    // base, base+1, ...
    public var gatewayIP: String   // ".5", ".6", ... (full IP)
}
public enum NodeRole: String, Codable, Sendable { case controlPlane, worker }

// Added to ClusterDescriptor (backward-compatible decode: defaults to [single host control-plane] when absent)
public var nodes: [NodeDescriptor]
```

## Work Breakdown

In dependency order. **Hot-spot files require a sole owner** (following ADR-0021 §F discipline).

### Phase 0 — Foundation + Design Finalization (critical path / small team, mostly sequential)

| ID | Task | Files (sole owner) | Depends on |
|---|---|---|---|
| **N-0** | Finalize ADR + append detailed design for pod→gateway routing (netns/route/resolv.conf specifics) to this ADR. Freeze interface contracts (type signatures below) | This ADR | — |
| **N-1** | `ClusterConfig`: kind-compatible YAML parser (`kind: Cluster`/`nodes[].role`, warn-and-ignore unknown keys). `NodeDescriptor`/`NodeRole`. `ClusterDescriptor.nodes` extension + backward-compatible decode | `Sources/ClusterManager/ClusterConfig.swift` (new), `ClusterDescriptor.swift` | N-0 |
| **N-2** | `ClusterPaths` per-node derivation (if needed) + extend `KubeletPortAllocator` to allocate in `[base,base+count)` bands + node name/IP/port calculation helpers | `ClusterPaths.swift`, `SubnetAllocator.swift` | N-0 |
| **N-3** | **run-node refactor skeleton**: introduce a structure in `KanataCommand.swift` that separates shared-service construction from per-node stack construction (TaskGroup launching per-node stacks as an array). Body to be filled in by subsequent tasks | `Sources/kanata/KanataCommand.swift` (sole owner) | N-0,N-1,N-2 |

### Phase 1 — Per-Node Implementation (after N-1 through N-3 complete, parallelizable)

| ID | Task | Files | Depends on |
|---|---|---|---|
| **N-4** | Generalize gateway in `PodRuntimeImpl`: remove the fixed `gatewayUID`, support arbitrary gateway UIDs. Convert to `gatewaySocketPath(uid:)`. Add argument for **node context (gateway IP)** to startPod. Reserve gateway IPs for each node in the IP pool | `Sources/PodRuntime/PodRuntimeImpl.swift` (sole owner) | N-3 |
| **N-5** | Per-node `GatewayVM`: UID=`kanata-gateway-<node>`, parameterize gateway IP/socket/coreDNS scope. Allow N instances to be started | `Sources/GatewayVM/GatewayVM.swift` (sole owner) | N-4 |
| **N-6** | Fan-out `ServiceProxyController`: single informer → apply nft to N gateways. DNS zone generated once | `Sources/GatewayVM/ServiceProxyController.swift`, `ProxyReconciler.swift` (sole owner) | N-5 |
| **N-7** | Per-node `PodController`: per-nodeName informer and work queue. Pass own node's gateway context when calling startPod. Add node label to logger | `Sources/PodController/` (sole owner) | N-3,N-4 |
| **N-8** | Per-node `NodeController`: register/Lease/Status for N nodes. Per-node kubeletPort/gatewayIP/labels(role). Attach control-plane role label | `Sources/NodeController/` (sole owner) | N-3 |
| **N-9** | N-instance `KubeletServer` (listening on distinct ports). Reflect per-node kubelet port/name in serving cert SANs | `Sources/KubeletServer/`, `Sources/kanata/KanataCommand.swift` coordination | N-3 |
| **N-10** | Pod→gateway routing implementation (per N-0 design): direct resolv.conf / default route to node gateway | `PodRuntime`/`PodHost` (coordinate with N-4) | N-0,N-4 |
| **N-11** | CLI: `create cluster --config <yaml>`. YAML → confirm `ClusterDescriptor.nodes` → assign node names/ports/IPs → persist. Show node count in `get nodes`/`get clusters` | `Sources/kanata/Commands/CreateCluster.swift` et al. (sole owner) | N-1,N-2 |
| **N-12** | PKI/kubeconfig: include all nodes' (name, host IP) in kubelet serving cert SANs. CP unchanged | `Sources/ControlPlane/` (sole owner) | N-1 |

### Phase 2 — Tests / e2e / Docs / Integration (after Phase 1)

| ID | Task | Depends on |
|---|---|---|
| **N-13** | Unit tests for `ClusterConfig`/`KubeletPortAllocator`/`ClusterDescriptor` | N-1,N-2 |
| **N-14** | Unit tests for per-node components (multiple GatewayVM instances, multiple PodController instances) | N-5,N-7 |
| **N-15** | e2e: `create cluster --config 3node.yaml` → 3 Nodes Ready → cross-node pod communication → schedule pods to each worker | N-11 |
| **N-16** | Docs: add multi-node sections to architecture.md / modules.md / user/configuration.md. Mark this ADR as Accepted | All |
| **N-17** | Integration, build green, all tests green, converge review feedback | All |

### Hot Spots (Sole Owner Strictly Enforced)

`KanataCommand.swift` (N-3), `PodRuntimeImpl.swift` (N-4), `GatewayVM.swift` (N-5),
`Package.swift` (N-1 owner consolidates), `CreateCluster.swift` (N-11), `ClusterDescriptor.swift` (N-1).

## Consequences

### Positive
- With a single host, single process, and single vmnet reservation, `kubectl get nodes` shows multiple nodes — a kind-like dev experience.
- Cross-node pod-to-pod communication works naturally via L2 sharing (no routing needed).
- Preserves ADR-0022's reservation model (multi-node adds neither processes nor reservations).

### Negative
- run-node structure shifts from "1 implicit node" to "shared infrastructure + per-node array." The refactor scope is broad.
- Per-node GatewayVMs increase microVM count (memory usage scales with node count).
- Since all nodes share the same physical host and the same InternalIP, true node failure isolation cannot be simulated (accepted trade-off for dev use).
- Single `ServiceProxyController` fan-out differs from independent per-node kube-proxy (v1 trade-off).

### Verification Gates (Done)
1. `create cluster --config 3node.yaml` results in control-plane + 2 workers = 3 Nodes Ready.
2. Schedule a pod via nodeSelector to each worker → Running; `kubectl logs/exec` works via per-node ports.
3. Cross-node pod-to-pod communication PASS; ClusterIP Service reachable and resolvable from pods on each node.
4. Without `--config`: single node, existing e2e green (backward-compatible). vmnet reservation = 1 (no exhaustion).
5. Existing M12–M23 e2e green.
6. **Pod egress regression** (due to D-5 behavioral change): pod internet egress works in both single-node and
   multi-node configurations (since the default route now goes through the gateway VM, exit must happen via
   gateway VM's ip_forward+masquerade to `.1`). Degradation where pod networking fails when gateway VM is not
   running is to be documented.

### Implementation Status (2026-06-21)

**Completed**:
- All work items N-0 through N-17 implemented. `swift build` green, `swift test` unit suite green
  (`ControlPlaneReadiness` / `PodControllerPerNodeTests` are fixed-sleep timing flakies under parallel load;
  they PASS when run in isolation; confirmed via review that they are not regressions and not due to shared state).
- Structural gates verified on paper: single source for gatewayUID / per-node N instance creation / logger isolation /
  single ServiceProxyController fan-out / control-plane role label.
- e2e scripts ready (`e2e/e2e-multinode.sh` T0-T6 + `e2e/manifests/3node-cluster.yaml`).

**Pending (requires real hardware)**:
- **Real-hardware e2e run** of gates 1–3 and 6 above (3 Nodes Ready / worker scheduling / cross-node communication /
  ClusterIP / egress). Scripts are ready; run with `make e2e-multinode` (`KANATA_E2E_HARDWARE=1`).
- Confirming that the routing change in D-5 (pod default route → gateway VM) actually works for ClusterIP/DNS/egress
  on real hardware. Includes real-hardware confirmation of the single-node latent bug fix.

## Alternatives (Rejected)
- **Separate process/network per node**: breaks cross-node pod communication and consumes vmnet reservations. Contradicts ADR-0022. Rejected.
- **Independent per-node kube-proxy (each node watches on its own)**: faithful but multiplies watch load by N. v1 uses single fan-out; reconsider in the future.
