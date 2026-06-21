# ADR-0014 — Static pod mechanism and self-hosted control plane

- Status: Draft
- Date: 2026-06-16
- Deciders: mazrean

## Context

M13 achieves two goals simultaneously:

1. **Static pod mechanism**: watch a manifest directory and feed pods directly to `PodRuntime`
   without going through the apiserver. Once the apiserver becomes reachable, create mirror pods
   on a best-effort basis.
2. **Self-hosted CP**: start etcd / kube-apiserver / kube-controller-manager / kube-scheduler
   as static pods on kanata and build a control plane without relying on kind.
   Minimum acceptance criterion: `kubectl get nodes` succeeds.

### Constraint summary

- **hostNetwork is out of scope**: explicitly noted in README §Out of scope; the current
  `validatePodSpec` sets Pod Failed when it detects `hostNetwork: true`
  (`Sources/PodController/PodController.swift:794`).
- **CP components require hostNetwork**: etcd / apiserver listen on the host IP / loopback by
  default, and kanata itself must be able to reach the apiserver.
- **vmnet subnet**: each Pod VM gets an IP inside `podSubnet` (e.g. `192.168.200.0/24`).
  kanata (the host Mac) is on the gateway side of the vmnet bridge and can therefore reach the
  Pod VM's IP (independent of `GatewayVM`'s DNAT).

---

## Comparison of CP networking approaches

### Option A: hostNetwork exception path for static pods only

Allow `hostNetwork: true` exclusively for static pods, make the apiserver listen on the Mac's
`127.0.0.1:6443` (or primary IP:6443), and point kanata's kubeconfig there.

#### Feasibility

The `hostNetwork` check in `validatePodSpec` (`PodController.swift:790`) needs to be bypassed
with a flag indicating the pod is a static pod. The current call path is:

```
PodController.reconcilePod -> validatePodSpec(pod)
```

The minimal change is for `reconcilePod` to detect an annotation (e.g.
`kanata.io/static-pod: "true"`) on the static pod's metadata and take a branch that skips
`validatePodSpec`.

However, how to realize hostNetwork at the VM level is a problem. kanata uses 1 Pod = 1 VM
(Apple Containerization), where the VM network connects to a `NATNetworkInterface`
(vmnet SHARED mode) (`ADR-0008`). There is no existing mechanism to bridge the host's loopback
or primary NIC into the VM's netns.

To place a VM directly in the Mac's netns using the Containerization framework, a
`BridgedNetworkInterface` or host netns sharing would be needed instead of
`NATNetworkInterface`. Based on the public API of apple/container and containerization at the
current version (0.33.4), no `NetworkInterface` implementation equivalent to hostNetwork is
publicly available.

In other words, **VM-level hostNetwork realization is an unproven blocker**; bypassing the
static pod flag alone is not sufficient.

#### Scope of changes

| File | Change |
|---|---|
| `Sources/PodController/PodController.swift` | Static pod bypass branch in `validatePodSpec` |
| `Sources/PodRuntime/PodRuntimeImpl.swift` (shim startup) | New NetworkInterface implementation to attach host NIC to VM |
| `Sources/kanata-pod-shim/` | CreatePod RPC extension: receive hostNetwork flag and change netns setup |
| `Sources/kanata/main.swift` | Startup flow to switch kubeconfig apiserver URL to localhost |

#### Evaluation

- Difficulty: **High**. VM hostNetwork requires unpublished containerization APIs or direct C
  vmnet calls; feasibility is unknown without a spike.
- Fatal blocker: **Yes**. Whether hostNetwork can be supported in containerization 0.33.4 is
  unknown (unproven).
- Recommendation: **Low**

---

### Option B: vmnet fixed IP assignment (recommended)

Assign a fixed IP from the vmnet subnet to CP VMs and point kanata's kubeconfig at that IP.
Does not use hostNetwork; rides the existing pod startup path
(NATNetworkInterface + fixed IP).

#### Confirming the reachability path

- **kanata to CP VM (apiserver)**: kanata (Mac host) and Pod VMs in the vmnet subnet
  (`podSubnet`) share the vmnet bridge. As confirmed in ADR-0008, kanata-netd owns
  VmnetNetwork, and kanata itself has an established record of reaching the gateway IP (`.1`)
  via `ServiceProxyController`. A TCP connection from kanata to a VM's fixed IP
  (e.g. `192.168.200.2`) is direct communication on the same vmnet segment.
- **VM-to-VM (etcd to apiserver, etc.)**: VM-to-VM communication within the same vmnet segment
  is proven by ADR-0008 S5-4 (ping 5/5 PASS). CP components can communicate even when placed
  in separate VMs.
- **apiserver to kanata kubelet**: the path where the apiserver connects to kanata's kubelet
  (host IP:10250 registered in `Node.status.addresses`) has been operational since M1.

#### Changes needed for fixed IP assignment

The current `PodRuntimeImpl.allocatePodIP` dynamically allocates addresses in the `.2`–`.254`
range (`Sources/PodRuntime/PodRuntimeImpl.swift:158`). Fixed IPs use addresses outside this
dynamic pool (e.g. reserve `.2`–`.9` as a static-pod-only range), and are passed directly to
`startPod` via `PodSpec.podIP`.

`StaticPodSource` (new module) will allow the fixed IP to be specified via a
`spec.hostIP` annotation or a field in the manifest when reading static pod manifests. The CP
bootstrap script (responsibility c) generates manifests with the annotation attached.

#### Scope of changes

| File / module | Change |
|---|---|
| `Sources/StaticPodSource/` (new) | manifest dir watching + Pod generation |
| `Sources/PodController/PodController.swift` | DI addition to accept `StaticPodEventSource` |
| `Sources/PodRuntime/PodRuntimeImpl.swift` | Reserve static IPs from pool (`reserveStaticIP`) |
| `Sources/kanata/main.swift` | `--static-pod-path` CLI flag + StaticPodSource initialization |
| `Sources/KanataCore/KanataConfig.swift` | Add `staticPodPath: String?` field |

#### Evaluation

- Difficulty: **Medium**. Rides the existing pod startup path; no changes to vmnet or shim.
  Only new code is the StaticPodSource module and DI addition to PodController.
- Fatal blocker: **None**. VM-to-VM / host-to-VM communication within the vmnet segment is
  proven.
- Recommendation: **High**

---

## Decision

**Option B (vmnet fixed IP) is adopted.**

Rationale:
- Option A requires unproven containerization API extensions to realize VM-level hostNetwork, and
  the blocker cannot be cleared without a spike.
- Option B uses the existing NATNetworkInterface / vmnet path as-is; kanata-to-VM TCP succeeding
  on the same segment can be inferred from the ADR-0008 proof.
- Fixed IP assignment via `PodSpec.podIP` has an established precedent in `GatewayVM.swift`,
  where GatewayVM already uses `podSubnet.1`.

The kubeconfig apiserver URL points to `https://<fixed-IP>:6443`.
Because kanata's own kubeconfig points to the apiserver started by a static pod, the bootstrap
order (place PKI + manifests before starting kanata) is the responsibility of the CP bootstrap
script.

### CP pod configuration: kubeadm-compatible 4 independent pods + per-VM fixed IPs

**Start CP components as 4 independent static pods, matching kubeadm's structure.**
Each component occupies 1 Pod = 1 VM. Fixed IPs are assigned only to apiserver and etcd.
controller-manager / scheduler are clients of the apiserver and do not need fixed IPs (no
`kanata.io/static-pod-ip` annotation).

```
kube-apiserver Pod    (fixed IP: 192.168.200.2) -- 0.0.0.0:6443
etcd Pod              (fixed IP: 192.168.200.3) -- 0.0.0.0:2379
                       apiserver -> etcd 192.168.200.3:2379
kube-controller-manager Pod (no fixed IP) -> apiserver 192.168.200.2:6443
kube-scheduler Pod          (no fixed IP) -> apiserver 192.168.200.2:6443
kanata (Mac host)           -> apiserver 192.168.200.2:6443
```

**apiserver-to-etcd communication targets the etcd VM's fixed IP `192.168.200.3:2379`, not
`127.0.0.1`.** VM-to-VM communication (apiserver to etcd) is based on the same-vmnet-segment
ping 5/5 PASS in ADR-0008 S5-4; TCP connectivity will first be verified by the M13 e2e.

#### Differences from kubeadm manifests

kubeadm-generated manifests contain `hostNetwork: true` and `hostPath` (PKI file mounts), both
of which are out of scope for the current kanata. In M13 these are treated as **static-pod-only
exceptions**:

- `hostNetwork: true`: for pods originating from a static pod
  (`kanata.io/static-pod: "true"` annotation), bypass the `validatePodSpec` hostNetwork check.
  However, on the VM side, actual hostNetwork is not realized; instead, a vmnet fixed IP is used
  as a substitute (the annotation acts as a flag meaning "interpret hostNetwork request as a
  fixed IP").
- `hostPath` (PKI): **Option C (virtiofs hostPath sharing) is adopted.** Mount the Mac host's
  PKI directory (e.g. `/etc/kanata/pki`) via virtiofs and map it to `/etc/kubernetes/pki` inside
  each CP VM. A PKI path must be added to kanata's hostPath allowlist; virtiofs mounting is
  permitted for static pods only.

#### Fixed IP assignment ranges

| Purpose | IP | Notes |
|---|---|---|
| GatewayVM | `192.168.200.1` | vmnet bridge GW |
| kube-apiserver | `192.168.200.2` | fixed via `kanata.io/static-pod-ip` |
| etcd | `192.168.200.3` | fixed via `kanata.io/static-pod-ip` |
| Reserved (CP extension) | `.4`–`.9` | unused |
| Normal pod dynamic allocation | `.10`–`.254` | PodRuntimeImpl dynamic allocation |

controller-manager / scheduler have no fixed IP (clients of the apiserver only; no
`kanata.io/static-pod-ip` annotation). Fixed IPs are specified via the
`kanata.io/static-pod-ip` annotation in the manifest; PodController injects them into
`PodSpec.podIP`.

### Mirror pod policy

- When the apiserver is available, POST a mirror pod with the
  `kubernetes.io/config.mirror` annotation after starting the static pod.
- kanata continues to operate even when the apiserver is absent (best-effort).
- mirror pod `metadata.name` = `<static-pod-name>-<nodeName>` (kubelet-compatible).
- mirror pod UID uses a stable UUID generated by `StaticPodSource` (derived deterministically
  by sha256-hashing the manifest content).

---

## Consequences

- `hostNetwork` remains out of scope for normal pods. `validatePodSpec` is bypassed for static
  pods only, but the VM side uses a vmnet fixed IP as a substitute (no actual host netns sharing).
- kanata's kubeconfig is either swapped after CP startup or the CP-pointing kubeconfig is passed
  via the existing `--kubeconfig` flag at startup.
- etcd data is stored in an emptyDir equivalent inside the Pod VM (lost on VM restart) in M13.
  Persistence (hostPath allowlist / virtiofs) is addressed in a future milestone.
- Fixed IPs are explicitly separated: GatewayVM (`.1`) / apiserver (`.2`) / etcd (`.3`) /
  reserved (`.4`–`.9`). Dynamic IP allocation for normal pods uses `.10`–`.254` to prevent
  collisions. controller-manager / scheduler use the dynamic allocation range.
- **VM-to-VM TCP reachability (apiserver to etcd:2379) is load-bearing**: the CP as a whole
  depends on the apiserver VM (`192.168.200.2`) being able to establish a TCP connection to the
  etcd VM (`192.168.200.3:2379`). ICMP (ping) is proven in ADR-0008 S5-4, but TCP has not been
  verified on real hardware. This is the largest risk point; it will first be verified by e2e-m13.
  If it fails, vmnet routing configuration will need to be revisited.
- **Memory for 4 VMs**: starting CP as 4 independent pods (etcd/apiserver/controller-manager/
  scheduler) brings up 4 additional Linux VMs on the Mac host. Each VM requires at minimum
  approximately etcd: 256 MB, apiserver: 512 MB, cm/scheduler: 256 MB each, totaling ~1.3 GB
  or more of additional memory pressure. This may be a constraint on lower-spec developer machines.
- PKI delivery uses **Option C (virtiofs hostPath sharing), implemented in `cp-bootstrap.sh`**.
  The Mac host's PKI directory is mounted via virtiofs to `/etc/kubernetes/pki` in each CP VM.
  The PKI path must be added to kanata's hostPath allowlist.
- e2e (e2e-m13.sh) verifies the minimum configuration of kanata + self-hosted CP passing
  `kubectl get nodes` without depending on kind.

---

## Addendum — Resource Bundle embedding of CP static pod manifests (M16)

- Date: 2026-06-18
- Status: Accepted

### Background and motivation

In M13, `cp-bootstrap.sh` heredocs generated CP static pod manifests into `$STATIC_POD_DIR`,
which kanata read via `--static-pod-path`. This approach had the following drawbacks:

- The script had to be run manually before starting kanata, making the default startup flow
  cumbersome.
- The manifests and binary were managed separately, making version mismatches easy to introduce.

### Decision

**Embed the 4 CP static pod manifests in kanata's Resource Bundle and materialize them on
startup by default.**

#### Embedded files

```
Sources/kanata/Resources/control-plane/
  etcd.yaml
  kube-apiserver.yaml
  kube-controller-manager.yaml
  kube-scheduler.yaml
```

The 4 files have the same content as the `cp-bootstrap.sh` heredoc body, with shell variables
replaced by the following placeholder tokens:

| Shell variable | Placeholder |
|---|---|
| `${CP_APISERVER_IP}` | `{{CP_APISERVER_IP}}` |
| `${CP_ETCD_IP}` | `{{CP_ETCD_IP}}` |
| `${PKI_DIR}` | `{{PKI_DIR}}` |
| `${K8S_VERSION}` | `{{K8S_VERSION}}` |
| `${ETCD_VERSION}` | `{{ETCD_VERSION}}` |

#### Startup flow (default: `--control-plane on`)

1. kanata calls `ControlPlaneStaticPods.materialize(into:parameters:logger:)` on startup.
2. Read `control-plane/*.yaml` from `Bundle.module` and substitute the 5 tokens with real
   arguments.
3. Write the substituted files to `--cp-manifest-dir` (default `~/.kanata/static-pods`).
4. Pass that directory to `StaticPodSource` to start the CP components.

#### Priority

Determined by the following 3 axes (higher takes precedence):

| Condition | Behavior |
|---|---|
| `--static-pod-path` is explicitly specified | **Skip** embedded materialize; use the specified directory as-is |
| `--control-plane on` (default) | Materialize the embedded template to `--cp-manifest-dir` and use it |
| `--control-plane off` | Disable static pods (do not start CP) |

An explicit `--static-pod-path` has the highest priority and skips embedded processing regardless
of the `--control-plane` setting.

#### CLI flags

| Flag | Default | Description |
|---|---|---|
| `--control-plane` | `on` | `on` uses the embedded CP; `off` runs without CP |
| `--cp-pki-dir` | `~/.kanata/pki` | Directory for PKI files (substituted for `{{PKI_DIR}}`) |
| `--cp-manifest-dir` | `~/.kanata/static-pods` | Destination directory for materialize |
| `--cp-apiserver-ip` | (derived as `.2` from podSubnet) | Fixed IP of the apiserver VM |
| `--cp-etcd-ip` | (derived as `.3` from podSubnet) | Fixed IP of the etcd VM |
| `--cp-k8s-version` | `v1.36.0` | Image tag for K8s components |
| `--cp-etcd-version` | `3.5.16-0` | Image tag for etcd |

#### Responsibility boundaries

| Responsibility | Owner |
|---|---|
| Materializing CP static pod manifests | kanata binary (`ControlPlaneStaticPods.swift`) |
| PKI/kubeconfig generation (openssl) | PKI section of `cp-bootstrap.sh` (unchanged) |
| Bootstrap token registration | `cp-bootstrap.sh` + e2e scripts (unchanged) |

`cp-bootstrap.sh` handles only PKI/kubeconfig generation. Manifest generation has been
transferred to the kanata binary (`ControlPlane` target), and the manifest-generation heredoc
in `cp-bootstrap.sh` has been removed.

### Consequences

- Because CP starts on the default kanata startup, `cp-bootstrap.sh` only needs to be run once
  beforehand for PKI/kubeconfig generation (no manifest generation required).
- `e2e-m13.sh` has switched to the embedded default path (`--control-plane on`). Explicit
  specification via `--static-pod-path` continues to work, but is no longer used in e2e.
- The manifest-generation heredoc in `cp-bootstrap.sh` has been removed; dual management is
  eliminated.
- Because the binary contains the manifests, template changes require a binary rebuild. This
  tradeoff is accepted as it naturally ensures version alignment.
