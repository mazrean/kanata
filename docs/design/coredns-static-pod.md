# Design: Migrating CoreDNS to a Static Pod

- Date: 2026-06-18
- Status: Confirmed
- Milestone: M18 (planned)
- Related ADR: ADR-0016-coredns-static-pod.md

---

## Overview

Migrate CoreDNS from the GatewayVM's second container (delivered via virtiofs) to a standalone Pod
managed by the CP static pod mechanism (`ControlPlaneStaticPods`).

Benefits of the migration:
- GatewayVM responsibilities are scoped to "NAT / proxy" only (DNS dependency removed)
- CoreDNS restarts become independent of the gateway VM lifecycle
- Manifests are embedded in the binary, ensuring version consistency automatically

---

## 1. CoreDNS Pod IP

| Purpose | IP | Notes |
|---|---|---|
| GatewayVM | `podSubnet.1` | vmnet bridge GW (no change) |
| kube-apiserver | `podSubnet.2` | Fixed via `kanata.io/static-pod-ip` (no change) |
| etcd | `podSubnet.3` | Fixed via `kanata.io/static-pod-ip` (no change) |
| **CoreDNS (new)** | **`podSubnet.4`** | Fixed via `kanata.io/static-pod-ip` |
| Reserved (CP expansion) | `.5`–`.9` | Unused |
| Dynamic allocation for regular Pods | `.10`–`.254` | Dynamically assigned by PodRuntimeImpl |

Token name in manifest: `{{CP_DNS_IP}}`

Derive `podSubnet.4` as the default in `KanataCommand.swift`
(e.g., podSubnet=`192.168.200.0` → `192.168.200.4`).
Override with CLI flag `--cp-dns-ip`.

---

## 2. CoreDNS Manifest (coredns.yaml) and Config Dir Delivery

### 2-1. Manifest Token List

Tokens to add to `coredns.yaml`:

| Token | Example Value | Description |
|---|---|---|
| `{{CP_DNS_IP}}` | `192.168.200.4` | Fixed IP of the CoreDNS Pod |
| `{{COREDNS_CONFIG_DIR}}` | `~/.kanata/run/coredns` | Path to the host-side config directory |
| `{{K8S_VERSION}}` | `v1.36.0` | (existing) |

### 2-2. Host-Side Config Directory

Default path: `~/.kanata/run/coredns`
(Under runDir. Default `runDir` = `~/.kanata/run` + `/coredns`)

Expanded in the manifest as `hostPath.path: {{COREDNS_CONFIG_DIR}}`.
On the Swift side, add a `coreDNSConfigDir` parameter to `ControlPlaneStaticPods.Parameters`,
overridable via the `KanataCommand` flag `--cp-dns-config-dir` (default: `<runDir>/coredns`).

### 2-3. Corefile Generation Timing and Ownership

| Phase | Owner | Action |
|---|---|---|
| kanata startup (materialize) | `ControlPlaneStaticPods.materialize()` | Expands `coredns.yaml` only; does not generate Corefile |
| Before GatewayVM startup | `prepareCoreDNSConfigDir()` currently called by `GatewayVM.ensureRunning()` | **Relocate this call for CoreDNS static pod** |
| Before static pod startup | `KanataCommand.run()` (immediately after materialize) | Calls **`prepareCoreDNSConfigDir(at: coreDNSConfigDir)`** to write the Corefile and an empty `cluster.hosts` |
| DNS zone update | `DnsZoneReconciler.applyDNSZone()` | Atomically rewrites `<coreDNSConfigDir>/cluster.hosts` (no change) |

Corefile uses two server blocks (ADR-0026): `cluster.local` is answered authoritatively
from `cluster.hosts`, and the root zone forwards to discovered host resolvers + public
fallback. The `forward` directive omitted in ADR-0011 is now restored because VM IP
egress works (e2e T6, vmnet SHARED NAT, masquerade).

```
cluster.local in-addr.arpa ip6.arpa {
    hosts /etc/coredns/cluster.hosts {
        ttl 30
        reload 5s
    }
    cache 30
    errors
}
. {
    forward . <UPSTREAM...> {
        max_concurrent 1000
        policy sequential
    }
    cache 30
    errors
    log . {class error}
}
```

`<UPSTREAM...>` is the space-joined upstream list produced by `HostDNSResolver` at
cluster start: discovered host DNS (via `SCDynamicStore`) filtered to remove loopback,
link-local, cluster IPs, and IPv6, with `1.1.1.1 8.8.8.8` appended as public fallback.
With `policy sequential`, the public fallback is reached only when the host resolvers are
unreachable/down (health probe failure); a host resolver that *answers* with
SERVFAIL/REFUSED/NXDOMAIN is honored and does not fail over — so split-horizon DNS (a VPN
internal resolver that does not answer external names) is a known limitation. The `loop`
plugin is omitted — see ADR-0026 for full rationale and the PTR limitation.

### 2-4. coredns.yaml Overview

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: coredns
  namespace: kube-system
  annotations:
    kanata.io/static-pod: "true"
    kanata.io/static-pod-ip: "{{CP_DNS_IP}}"
spec:
  containers:
  - name: coredns
    image: docker.io/coredns/coredns:{{K8S_VERSION}}
    # distroless: no shell. Corefile is present via hostPath mount.
    command: ["/coredns", "-conf", "/etc/coredns/Corefile"]
    volumeMounts:
    - name: coredns-config
      mountPath: /etc/coredns
  volumes:
  - name: coredns-config
    hostPath:
      path: {{COREDNS_CONFIG_DIR}}
      type: DirectoryOrCreate
  restartPolicy: Always
```

> The `docker.io/coredns/coredns` tag uses a version independent of the K8s version,
> so `{{K8S_VERSION}}` should be split into a dedicated CoreDNS token `{{COREDNS_VERSION}}`.
> Default value: `1.12.1`. CLI flag: `--cp-coredns-version`.

### 2-5. GatewayVM Changes

**Remove** the following from `GatewayVM.swift`:
- `ContainerSpec` for the `coreDNSContainerID` container
- `coreDNSVolumeName` / `coreDNSMountPath` constants
- `coreDNSConfigDirName` constant
- `prepareCoreDNSConfigDir(at:)` method (→ relocated to `ControlPlaneStaticPods` or `KanataCommand`)
- `VolumeSpec(name: coreDNSVolumeName, hostPath: configDir)` from `startPod`'s `volumes`

The `GatewayControl.applyDNSZone()` protocol method **remains**.
The `GatewayVM.applyDNSZone()` implementation continues writing, with `configDir` updated to `<runDir>/coredns`
(the CoreDNS static pod config dir).

---

## 3. Switching kube-dns (10.96.0.10) to the CoreDNS Pod IP

### 3-1. Current State

`ProxyReconciler.buildNftRuleset()` detects the Service with `clusterDNS` (default `10.96.0.10`)
and generates a fixed DNAT to `gatewayIP:53` (the GatewayVM IP) instead of an endpoint-based DNAT.

```
ip daddr 10.96.0.10 udp dport 53 ct state new dnat to <gatewayIP>:53
ip daddr 10.96.0.10 tcp dport 53 ct state new dnat to <gatewayIP>:53
```

CoreDNS inside the GatewayVM listens on `:53`, so queries reach it.

### 3-2. Routing After Migration

The CoreDNS static pod IP (`podSubnet.4`) becomes the direct logical destination.
The CoreDNS VM resides within the vmnet segment; TCP/UDP from the kanata host (Mac) can reach it
(same routing rationale as ADR-0014 option B).

nft DNAT rewrite:

```
# After migration
ip daddr 10.96.0.10 udp dport 53 ct state new dnat to <coreDNSIP>:53
ip daddr 10.96.0.10 tcp dport 53 ct state new dnat to <coreDNSIP>:53
```

### 3-3. Changes

Add a `coreDNSIP: String` parameter to `ProxyReconciler.init()` and replace
the DNAT target from `gatewayIP` to `coreDNSIP`.

Update the `ProxyReconciler` initialization in `KanataCommand.run()`:
```swift
ProxyReconciler(
    gatewayControl: gatewayVM,
    clusterDNS: "10.96.0.10",
    coreDNSIP: coreDNSIP,   // added (derived from podSubnet.4)
    logger: ...
)
```

No EndpointSlice changes required. The kube-dns Service endpoint is not modified;
the nft DNAT forwards queries to the CoreDNS Pod IP.

---

## 4. Startup Order and Bootstrap

```
kanata startup
  │
  ├─ 1. podSubnet determined (netd alignment)
  │
  ├─ 2. prepareCoreDNSConfigDir(at: coreDNSConfigDir)
  │      Writes Corefile and empty cluster.hosts
  │      (prepares host-side files before static pod startup)
  │
  ├─ 3. ControlPlaneStaticPods.materialize(into: cpManifestDir, parameters: ...)
  │      Expands 5 manifests including coredns.yaml
  │
  ├─ 4. GatewayVM.ensureRunning()  ← simplified after CoreDNS container removal
  │
  ├─ 5. StaticPodSource starts → detects coredns.yaml → hands off to PodController
  │
  └─ 6. PodController → PodRuntime → CoreDNS VM starts (IP: podSubnet.4)
           virtiofs mounts /etc/coredns → <coreDNSConfigDir>
```

### Notes

- **ProxyReconciler may apply nft rules before the CoreDNS VM finishes starting.**
  This is the same situation as existing CP Pods (apiserver/etcd). DNS queries will be
  dropped until the CoreDNS VM becomes Ready, but recovery is automatic once it is.
  Regular Pods with `dnsPolicy: ClusterFirst` will timeout and retry, so the impact is limited.

- It is no longer necessary to call `prepareCoreDNSConfigDir` **before GatewayVM startup**
  (CoreDNS is now a separate static pod VM, independent of GatewayVM).
  However, since virtiofs mounts a directory snapshot at `startPod` time, the directory
  and files must be prepared before the CoreDNS Pod's `startPod` is called.
  Run `prepareCoreDNSConfigDir` in the same phase as materialize (step 2).

---

## 5. Affected Scope and Regression Risks

### Affected Scope

| Component | Change | Risk |
|---|---|---|
| `Sources/ControlPlane/Resources/control-plane/coredns.yaml` | New addition | Low — manifest addition only |
| `Sources/ControlPlane/ControlPlaneStaticPods.swift` | Add `"coredns"` to `templateNames`; add `coreDNSConfigDir`, `coreDNSVersion`, `coreDNSIP` to `Parameters` | Low |
| `Sources/kanata/KanataCommand.swift` | Add `--cp-dns-ip`, `--cp-dns-config-dir`, `--cp-coredns-version` flags; add `prepareCoreDNSConfigDir` call; update `ProxyReconciler` init | Medium — follows the pattern of existing flags |
| `Sources/GatewayVM/GatewayVM.swift` | Remove CoreDNS container; remove `prepareCoreDNSConfigDir`; update `applyDNSZone` configDir path | Medium — Pod configuration change in GatewayVM |
| `Sources/GatewayVM/ProxyReconciler.swift` | Change DNAT target from `gatewayIP` to `coreDNSIP` parameter | Low — localized change |
| `Sources/PodRuntime/PodRuntimeImpl.swift` | Remove `coredns` `ContainerSpec` from `reattachGateway` | Low |

### Regression Risks

| Risk | Description | Mitigation |
|---|---|---|
| CoreDNS VM ↔ host TCP reachability | Whether UDP/TCP to podSubnet.4 VM arrives the same way as via GatewayVM | Same vmnet path as ADR-0014 option B. Proven with apiserver (podSubnet.2) in M13 e2e |
| virtiofs noexec | Whether virtiofs hostPath mount for CoreDNS static pod is executable | GatewayVM's CoreDNS virtiofs already has no noexec (verified in M15) |
| DNS unavailability window | If a Pod requests DNS before CoreDNS VM is Ready | Natural recovery via timeout/retry. CP Pods should use dnsPolicy=None |
| M14 probe in-VM | Probes exec from inside the VM, so no DNS dependency. No impact | — |
| M12 node identity | kubelet node cert is DNS-independent. No impact | — |
| GatewayVM recovery (recoverPods) | coredns must be removed from ContainerSpec in reattachGateway | Explicitly listed in PodRuntimeImpl.swift changes |
| `applyDNSZone` configDir path | After migration, writes to `<runDir>/coredns`. GatewayVM continues writing via the direct path | Only a variable substitution; no logic change |

---

## 6. Per-File Change Instructions (Assignee Breakdown)

### manifest-eng (Task #2)

**Responsibility**: coredns.yaml embedding, manifest extension, CLI flag addition, `prepareCoreDNSConfigDir` relocation

| File | Change |
|---|---|
| `Sources/ControlPlane/Resources/control-plane/coredns.yaml` | New file. Manifest with `{{CP_DNS_IP}}`, `{{COREDNS_CONFIG_DIR}}`, `{{COREDNS_VERSION}}` tokens |
| `Sources/ControlPlane/ControlPlaneStaticPods.swift` | Add `coreDNSIP: String`, `coreDNSConfigDir: String`, `coreDNSVersion: String` fields to `Parameters`. Add token substitution in `render()`. Add `"coredns"` to `templateNames` |
| `Sources/kanata/KanataCommand.swift` | Add `--cp-dns-ip` (default: `podSubnet.4`), `--cp-dns-config-dir` (default: `<runDir>/coredns`), `--cp-coredns-version` (default: `1.12.1`) flags. Pass new parameters to `materialize()` call. Call `prepareCoreDNSConfigDir(at: coreDNSConfigDir)` after materialize (callee: GatewayVM or a new helper function) |

Relocation target for `prepareCoreDNSConfigDir`: define inline in `KanataCommand` as
`private func prepareCoreDNSConfigDir(at: String) throws` (copy logic from GatewayVM; Corefile content is identical).

### gateway-eng (Task #3)

**Responsibility**: Remove CoreDNS from GatewayVM and switch the cluster.hosts write target to the new config dir

| File | Change |
|---|---|
| `Sources/GatewayVM/GatewayVM.swift` | Remove constants `coreDNSContainerID`, `coreDNSVolumeName`, `coreDNSMountPath`, `coreDNSConfigDirName`. Remove `prepareCoreDNSConfigDir()` method. Remove CoreDNS `ContainerSpec` from `startPod` containers array. Remove `VolumeSpec(name: coreDNSVolumeName, ...)` from volumes array. Change `applyDNSZone()` `configDir` to `"\(runDir)/coredns"` (hard-coded string or injected via init parameter) |
| `Sources/PodRuntime/PodRuntimeImpl.swift` | Remove `ContainerSpec(name: "coredns", ...)` from `reattachGateway()` containers array |

### routing-eng (Task #4)

**Responsibility**: Switch nft DNAT target to the CoreDNS Pod IP

| File | Change |
|---|---|
| `Sources/GatewayVM/ProxyReconciler.swift` | Add `coreDNSIP: String` parameter to `init()` (replacing the `gatewayIP` default). Replace `\(gatewayIP):53` in DNAT rule generation with `\(coreDNSIP):53`. Update header comment explaining the DNS special-case handling |
| `Sources/kanata/KanataCommand.swift` | Pass `coreDNSIP: coreDNSIP` to `ProxyReconciler` initialization |

---

## 7. Summary of Confirmed Design Decisions

| Item | Confirmed Value |
|---|---|
| CoreDNS Pod IP | `podSubnet.4` (e.g., `192.168.200.4`) |
| Manifest token (IP) | `{{CP_DNS_IP}}` |
| Manifest token (config dir) | `{{COREDNS_CONFIG_DIR}}` |
| Config dir default path | `<runDir>/coredns` (= `~/.kanata/run/coredns`) |
| CLI flag (IP) | `--cp-dns-ip` |
| CLI flag (config dir) | `--cp-dns-config-dir` |
| CLI flag (CoreDNS version) | `--cp-coredns-version` |
| CoreDNS image default | `docker.io/coredns/coredns:1.12.1` |
| Corefile generation timing | Immediately after materialize at kanata startup (before static pod starts) |
| Corefile generation owner | `KanataCommand.prepareCoreDNSConfigDir(at:)` |
| DnsZoneReconciler write target | `<runDir>/coredns/cluster.hosts` (no change; path only updated) |
| nft DNAT target | `coreDNSIP` parameter in `ProxyReconciler` (`podSubnet.4`) |
| EndpointSlice changes | Not required |
