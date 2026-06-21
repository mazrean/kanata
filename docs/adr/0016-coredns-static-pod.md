# ADR-0016 — Moving CoreDNS from GatewayVM Container to CP Static Pod

- Status: Accepted
- Date: 2026-06-18
- Deciders: mazrean

## Context

Currently CoreDNS runs as the second container (`coredns`, `docker.io/coredns/coredns:1.12.1`) in the GatewayVM. Configuration files (`Corefile`, `cluster.hosts`) are delivered to the GatewayVM by mounting the host-side `<runDir>/gateway-coredns/` directory via virtiofs.

This approach has the following problems:

1. **Tight coupling to the GatewayVM lifecycle**: restarting CoreDNS requires restarting the GatewayVM (NAT kernel). The failure domain for the NAT component and the DNS component is not isolated.
2. **Mixed responsibilities**: the GatewayVM holds both "NAT / proxy" and "DNS" responsibilities. This deviates from the design intent of ADR-0005 (gateway-vm-networking).
3. **Static pod mechanism underutilized**: M16 established the materialize mechanism for CP static pods (etcd/apiserver/cm/scheduler). Placing CoreDNS on the same mechanism centralizes manifest management.

The CP fixed IP reservation range (`.4`–`.9`) defined by ADR-0014 has available addresses; `.4` can be assigned to the CoreDNS Pod.

## Decision

**Run CoreDNS as an independent CP static pod and remove the CoreDNS container from the GatewayVM.**

### 1. CoreDNS Pod IP

Pin `podSubnet.4` via the `kanata.io/static-pod-ip` annotation.

| Purpose | IP | Note |
|---|---|---|
| GatewayVM | `podSubnet.1` | unchanged |
| kube-apiserver | `podSubnet.2` | unchanged |
| etcd | `podSubnet.3` | unchanged |
| **CoreDNS** | **`podSubnet.4`** | new |
| Reserved | `.5`–`.9` | unused |
| Normal Pod dynamic allocation | `.10`–`.254` | unchanged |

Manifest token: `{{CP_DNS_IP}}`.  
Can be overridden with the CLI flag `--cp-dns-ip` (default: derive `.4` from `podSubnet`).

### 2. Configuration File Delivery

Host-side config directory: `<runDir>/coredns` (default: `~/.kanata/run/coredns`)

The manifest receives the hostPath via the `{{COREDNS_CONFIG_DIR}}` token, expanded to the actual path during `ControlPlaneStaticPods.materialize()`.

Responsibility for generating the Corefile moves to `KanataCommand.run()`. Immediately after materialize (before static pod `startPod`), call `prepareCoreDNSConfigDir(at: coreDNSConfigDir)` to write `Corefile` and an empty `cluster.hosts`. The content is identical to the current `GatewayVM.prepareCoreDNSConfigDir()` (hosts plugin + reload 5s + cache + errors + log; forward is still omitted).

`DnsZoneReconciler.applyDNSZone()` writes to `<runDir>/coredns/cluster.hosts`. The file propagates into the CoreDNS static pod VM at `/etc/coredns/cluster.hosts` via virtiofs, and `reload 5s` picks it up automatically (the path where the noexec issue was resolved in M15).

### 3. Switching kube-dns (10.96.0.10) → CoreDNS Pod IP

`ProxyReconciler` currently DNAT's queries destined for kube-dns (`clusterDNS`) to `gatewayIP:53`. Replace this with a fixed DNAT to `coreDNSIP:53` (`podSubnet.4`).

```
# Before migration
ip daddr 10.96.0.10 udp/tcp dport 53 ct state new dnat to <gatewayIP>:53

# After migration
ip daddr 10.96.0.10 udp/tcp dport 53 ct state new dnat to <coreDNSIP>:53
```

Add a `coreDNSIP: String` parameter to `ProxyReconciler.init()`. No changes to EndpointSlice / Service manifests are needed.

Because the CoreDNS Pod VM has a fixed IP within the vmnet segment, UDP/TCP port 53 reachability from the GatewayVM root netns is satisfied via intra-vmnet-segment communication, the same mechanism as ADR-0014 option B.

### 4. Startup Order

```
1. podSubnet determined (netd alignment)
2. prepareCoreDNSConfigDir(at: <runDir>/coredns)  ← write Corefile + cluster.hosts
3. ControlPlaneStaticPods.materialize()           ← deploy 5 manifests including coredns.yaml
4. GatewayVM.ensureRunning()                      ← no CoreDNS container (simplified)
5. StaticPodSource starts → detects coredns.yaml → passes to PodController
6. PodController → PodRuntime → CoreDNS VM starts (IP: podSubnet.4)
```

While the CoreDNS VM is coming up, queries to kube-dns are DROPped. This is the same pattern as waiting for apiserver/etcd static pods, and DNS loops do not occur because CP Pods use `dnsPolicy: None`.

### 5. New CLI Flags

| Flag | Default | Description |
|---|---|---|
| `--cp-dns-ip` | derived from `podSubnet.4` | Fixed IP for the CoreDNS Pod |
| `--cp-dns-config-dir` | `<runDir>/coredns` | Host-side path of the config directory |
| `--cp-coredns-version` | `1.12.1` | CoreDNS image tag |

### 6. Changed Files

| File | Change | Owner |
|---|---|---|
| `Sources/ControlPlane/Resources/control-plane/coredns.yaml` | new file | manifest-eng |
| `Sources/ControlPlane/ControlPlaneStaticPods.swift` | extend `Parameters`, add `"coredns"` to `templateNames` | manifest-eng |
| `Sources/kanata/KanataCommand.swift` | add 3 CLI flags, add `prepareCoreDNSConfigDir` call, update materialize parameters, update `ProxyReconciler` initialization | manifest-eng / routing-eng |
| `Sources/GatewayVM/GatewayVM.swift` | remove CoreDNS container, remove `prepareCoreDNSConfigDir`, update `applyDNSZone` configDir | gateway-eng |
| `Sources/PodRuntime/PodRuntimeImpl.swift` | remove `coredns` from `reattachGateway` containers | gateway-eng |
| `Sources/GatewayVM/ProxyReconciler.swift` | add `coreDNSIP` parameter to `init()`, update DNAT target | routing-eng |

For detailed change instructions, see `docs/design/coredns-static-pod.md` §6.

## Consequences

- The GatewayVM's responsibility is narrowed to "NAT / proxy," and DNS failures are isolated.
- CoreDNS manifests are managed by `ControlPlaneStaticPods`, and version alignment is automated.
- DNS is temporarily unavailable while the CoreDNS VM is starting (during the startup sequence). CP Pods use `dnsPolicy: None` and are unaffected. Normal Pods recover naturally through timeout/retry.
- The `gatewayIP` parameter in `ProxyReconciler` continues to be used for other ClusterIP service proxying. Separating out the DNS-specific `coreDNSIP` makes the responsibility of each parameter clear.
- The virtiofs hostPath mount uses the same mechanism as CoreDNS on the GatewayVM (confirmed noexec-free in M15), so there are no new unproven risks.
- The `applyDNSZone` write target path changes from `<runDir>/gateway-coredns` to `<runDir>/coredns`. If the old directory remains after a kanata restart, the CoreDNS static pod does not reference it, so there are no migration side effects.
