# ADR-0011 — Gateway VM: netns Strategy and GatewayControl Protocol

- Status: Accepted
- Date: 2026-06-13
- Deciders: mazrean

## Context

ADR-0005 selected the gateway VM approach (NAT kernel + masquerade).
During implementation phase G1, two decisions needed to be made:

1. **G1a: Which network namespace to run nft / sysctl in**
   - When calling nft via a container inside the gateway VM (`nicolaka/netshoot`),
     it was unclear whether that container would have a dedicated netns or would share the VM's root netns.
   - A dedicated netns would require `ip netns exec` or `nsenter`;
     sharing the VM root netns would allow nft to be invoked directly via `execInContainer`.

2. **GatewayControl Protocol Design**
   - How to define the interface by which ProxyReconciler (G2) and the DNS zone generator (G3b)
     communicate with the gateway VM.

### G1a Investigation Results

Examined the namespace list in `LinuxContainer.swift:416` (containerization library):

```swift
var namespaces = [
    .ipc,
    .mount,
    .pid,
    .uts,
]
```

`.network` is not included. That is, `LinuxContainer` **shares the VM root netns**.
Commands executed via `execInContainer` act directly on the VM root netns.

This means:
- `nsenter` / `ip netns exec` are not needed
- nft table and sysctl changes can be applied directly via `execInContainer("sh", "-c", "...")`
- No need to prepare a dedicated "host-network" container inside the gateway VM

## Decision

### G1a: Adopt the Direct VM Root netns Approach

The gateway VM container (`gw`, `nicolaka/netshoot`) shares the VM root netns.
nft / sysctl / ip commands are applied directly to the VM root netns via `GatewayVM.execInContainer`.

Rationale:
- `LinuxContainer` in the containerization library does not create a `.network` namespace (guaranteed by the implementation)
- No extra namespace operation layer means a simpler design with fewer failure points

### GatewayControl Protocol

```swift
public protocol GatewayControl: Actor {
    func ensureRunning() async throws
    func applyNftRuleset(_ ruleset: String) async throws
    func applyDNSZone(_ zoneData: String) async throws
}
```

- `ensureRunning()`: starts the gateway VM idempotently. Internally verifies the NAT kernel,
  pulls vminit/netshoot images, restores vmnet, starts the LinuxPod, enables ip_forward,
  and loads the nft base table.
- `applyNftRuleset(String)`: receives the full nft ruleset string from ProxyReconciler (G2)
  and applies it via `nft -f -`. Falls back to the base table on failure.
- `applyDNSZone(String)`: receives CoreDNS zone data (implemented in G3b).

### Gateway VM Configuration

| Item | Value |
|---|---|
| Kernel | `linux-6.18.5-kanata-nat` (`.artifacts/nat-kernel/vmlinux`) |
| Base image | `docker.io/nicolaka/netshoot:latest` |
| Container ID | `gw` (static) |
| Gateway IP | The `.1` address of podSubnet (e.g., `192.168.210.1`) |
| nft table name | `kanata_proxy` (managed by ProxyReconciler) |

### Rejected Alternatives

- **Dedicated netns container approach**: unnecessary since `LinuxContainer` does not create `.network`.
  If upstream containerization adds `.network` in the future, this must be reconsidered.
- **Mac userspace proxy**: rejected as X1 in ADR-0005.

## Consequences

- Code is written on the premise that nft/sysctl can be applied directly to the VM root netns via `execInContainer`.
  If the containerization library adds the `.network` namespace to `LinuxContainer`,
  the command execution paths in `GatewayVM.applyNftRuleset` / `ensureRunning` must be revisited.
- The `GatewayControl` protocol decouples ProxyReconciler and the DNS zone generator from
  GatewayVM implementation details, making them testable (via StubGatewayControl in unit tests).
- The gateway VM calls `ensureRunning` once at kanata process startup,
  then updates configuration idempotently via `applyNftRuleset` / `applyDNSZone`.
- When the NAT kernel is absent (`!FileManager.default.fileExists(atPath: natKernelPath)`),
  the gateway VM is not started. ClusterIP / DNS will be unavailable, but Pods themselves continue to operate.

## M7 MVP Scope and Deferrals

### Included in M7 (MVP)

| Feature | Owner | Implementation |
|---|---|---|
| Gateway VM boot (NAT kernel + ip_forward + nft base table) | vm-track (G1) | `GatewayVM.swift` |
| Service/EndpointSlice watch (cluster-wide, 5-minute resync) | k8s-track (G2) | `ServiceInformer.swift`, `EndpointSliceInformer.swift` |
| ClusterIP DNAT + masquerade (ProxyReconciler) | k8s-track (G2) | `ProxyReconciler.swift` |
| type=ClusterIP Services only | k8s-track (G2) | - |
| Ready endpoints only / numgen random load balancing | k8s-track (G2) | `ProxyReconciler.swift` |
| CoreDNS startup + resolv.conf injection (dnsPolicy=ClusterFirst) | vm-track (G3a) | `GatewayVM.swift` |
| DNS zone generation (`<svc>.<ns>.svc.cluster.local` A records) | k8s-track (G3b) | `DnsZoneReconciler.swift` |
| kube-dns (10.96.0.10) DNAT | automatically included by ProxyReconciler | `ProxyReconciler.swift` |

### Explicitly Deferred to M8 or Later

| Feature | Reason |
|---|---|
| NodePort / LoadBalancer / ExternalName Service | M7 limited to ClusterIP; extend ProxyReconciler when adding |
| sessionAffinity | Requires nft `ct` module; significant additional work |
| Headless Service | DNS must return an array of A records; address when migrating to CoreDNS `kubernetes` plugin |
| Topology Aware Routing / trafficPolicy=Local | M7 distributes evenly across all endpoints |
| SRV records / PTR records | Address when migrating to `file` plugin + proper zone files |
| CSR rotation | Already deferred to M8 in ADR-0001 |
| Gateway VM HA redundancy | M7 uses a single VM; HA to be considered in a future ADR |
| Migration to CoreDNS `kubernetes` plugin | M7 MVP uses file/hosts plugin; current approach requires no apiserver credentials |
| Re-run setupGateway after full gateway VM restart | Autonomous startup with virtiofs-mounted Corefile resolves crash loops; re-running setupGateway after performRestart deferred to M8 or later |
| Investigation of numgen random bias | M7 adopts `numgen inc` (deterministic round-robin). An event where `numgen random` always returned index 0 was observed in the gateway VM's low-entropy environment (minimal NAT kernel). If RNG distribution is needed in the future, investigate kernel RNG initialization (e.g., `/dev/urandom` seeding) |
| nft LB two-stage DNAT using marks | The `dnat to numgen map {...}` form does not distribute per-connection even with ct state new (spike-gw-diag test2 measured: all 20 flows to backend-a). Adopted the two-stage `numgen inc → meta mark → mark-based dnat` approach (test1 confirmed 5/5 distribution). N+1 rule: `ct state new meta mark set numgen inc mod N` + `ct state new meta mark <i> dnat to <ep_i>` × N. Place the mark set first so the mark is visible within the same prerouting chain. Single endpoint uses `ct state new dnat to <ep>` only (no mark needed) |
| musl bare FQDN resolution constraint | ndots:5 is correct K8s standard. musl (Alpine/curlimages) getaddrinfo appends search domains to a 4-dot bare FQDN and hits NXDOMAIN, then does not fall through to the absolute name. Same behavior in actual K8s Alpine Pods. kanata's DNS implementation is correct (nslookup, trailing-dot, and glibc all resolve). e2e T3 changed to short-name curl (common real-app usage) + nslookup to confirm FQDN record presence |

## G8: Gateway Container Lightweighting (2026-06-14)

### Problem

Pulling and extracting the `nicolaka/netshoot:latest` rootfs (~600 MB) was taking ~2.5 minutes,
bottlenecking and destabilizing gateway boot.

### Why Option A (alpine + apk add at boot time) Failed

The gateway VM's `NATNetworkInterface` sets the default route to `.1` (itself), so it cannot reach the external internet. `apk add` could not reach 8.8.8.8 / alpine mirrors; even after 60s of retries, `nft` was not usable.

### Adopted Approach: Option B — Pre-baked Image Loaded Locally

| Item | Value |
|---|---|
| gw image | `docker.io/kanata/gateway:latest` (local build) |
| Base | `alpine:3.21` |
| Pre-baked packages | `nftables iproute2 netcat-openbsd` (sysctl is busybox built-in) |
| Build procedure | `make build-gw-image` → output in OCI Layout format at `.artifacts/gw-image/` |
| Import path | `GatewayVM.ensureRunning` → `ImageStore.load(from: .artifacts/gw-image)` |
| shim pull | `store.get(reference:)` hits cache → skips network pull |
| gw command | `["sleep", "infinity"]` (no apk needed) |
| Tooling-ready check | Up to 10s (2s × 5 retries) until `nft list ruleset` succeeds |

**Build procedure**: run `docker buildx build --builder oci-builder --platform linux/arm64 --output type=oci,dest=.tar` to output an OCI tar, then extract. Requires a `docker-container` builder (the standard `docker` driver does not support the OCI exporter).

**Restoring image reference name**: the `index.json` manifest in the OCI Layout includes the annotation `io.containerd.image.name: docker.io/kanata/gateway:latest`, allowing `store.load()` to restore the correct reference name.

**e2e prerequisite**: the `e2e-m7` target adds a check for the presence of `.artifacts/gw-image/`. `make build-gw-image` must be run beforehand.

## CoreDNS forward Removal (T3 fix, 2026-06-14)

**Symptom**: nslookup succeeds but curl exits with code 6 (DNS resolution failure).

**Root cause**: `Corefile` had `forward . 8.8.8.8 1.1.1.1` + `fallthrough`. curl/musl sends multiple queries with `ndots:5` + search domains. Names not in hosts were forwarded to 8.8.8.8, but the gateway VM's default route is `.1` (itself), so external reachability is impossible → timeout → curl gives up on resolution.

**Fix**: remove `forward . 8.8.8.8 1.1.1.1` and `fallthrough`. Names not in hosts now immediately return NXDOMAIN, so musl's search iteration completes quickly and FQDN names (which are in hosts) are guaranteed to resolve.

**Constraint**: the gateway CoreDNS is now dedicated to cluster DNS (external name resolution unavailable). This shares the same root cause as the M8 egress issue. Does not affect M7 scope.
