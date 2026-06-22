# ADR-0027 — IPv6 Egress from Pods via Gateway VM ip6 Masquerade

- Status: **Rejected** (2026-06-22) — superseded by hardware verification; ADR-0026's deferral stands.
- Date: 2026-06-22
- Deciders: mazrean
- Related: ADR-0005 (gateway VM networking), ADR-0011 (gateway VM netns), ADR-0023 (virtual multi-node), ADR-0026 (external DNS resolution)

## Rejection (2026-06-22) — the core premise is false on macOS

The real-hardware e2e gate (T8, `e2e/e2e-multinode.sh`) **disproved premise #2 below.**
Across all three Pods (worker-test-1/2 + single-node ipv6-test), CHECK-A (ULA address on
eth0) and CHECK-B (IPv6 default route) **passed**, but CHECK-C (reach `2606:4700:4700::1111`)
**failed every time.** The address/route wiring is correct; the final hop cannot egress.

Decisive host-only diagnosis (no cluster required) — source-pinned `ping6` from the host:

| source | result |
|---|---|
| GUA (`2400:4050:…`) | `exit 0` — reachable |
| ULA `fdbb:…` / `fd4f:…` / `fd81:…` / `fd4b:…` (all vmnet-assigned) | **FAIL — not NATed** |

**macOS's vmnet/host NAT66 does NOT translate a ULA (`fc00::/7`) source out to the host
GUA.** Only a GUA source egresses. The host itself cannot `ping6 -S <ula> <ext>`. Therefore
no amount of in-guest ULA masquerade can make Pod IPv6 egress work — the missing translation
is on the host, outside our control. Premise #2 ("ULA→GUA translation is handled by the vmnet
bridge") was an unverified assumption; the earlier "pre-implementation investigation" only ever
tested a **GUA** source (`ping6 google.com`), never a ULA source.

**ADR-0026's original deferral of IPv6 egress was correct.**

### Disposition
- Pod ULA assignment is gated off in `VmnetNetworkOwner.create` (force IPv4-only); the
  derivation + `ip6 masquerade` machinery (`IPv6Deriver`, `ProxyReconciler` ip6 block,
  `readBackIPv6`, e2e T8) is **retained** for a future host-side NPTv6/NAT66 ULA→GUA hop.
- e2e T8 remains as the acceptance gate that would prove a future fix.
- A working approach would require a host-side NPTv6 (prefix translation) or NAT66 of the
  vmnet ULA range to the host's GUA — not investigated here.

## Context (original proposal — retained for record)

ADR-0026 (external DNS resolution) explicitly deferred IPv6 egress with the note:

> *"IPv6 egress from VMs is unverified; IPv6 upstreams are filtered out for now.  
> IPv6 egress is deferred to future work."*

The deferral rested on the assumption that VM-level IPv6 egress was unproven and potentially broken.
That assumption has since been overturned by pre-implementation investigation:

1. **Host macOS has a GUA**: the development machine holds a globally routable IPv6 address
   (e.g. `2400:4050::/32` range) and `ping6 google.com` exits 0.
2. **vmnet provides NAT66 automatically**: `VZVmnetNetworkDeviceAttachment` in SHARED mode performs
   NAT66 for guest traffic sourced from ULA (`fd00::/8`) prefixes.  Guests cannot hold GUA addresses
   (vmnet enforces ULA-only assignment), but ULA→GUA translation is handled by the vmnet bridge on
   the host side.
3. **nat-kernel already supports ip6 NAT**: the custom kernel built for the gateway VM
   (`linux-6.18.5-kanata-nat`, ADR-0005) was compiled from containerization's `kernel/config-arm64`,
   which enables `CONFIG_NF_NAT=y`, `CONFIG_NFT_NAT=y`, `CONFIG_NFT_MASQ=y` — all for both IPv4
   and IPv6.  `nft add table ip6 …` succeeds on this kernel.
4. **`VmnetNetwork.Interface` already carries IPv6 fields**: the containerization framework's
   `VmnetNetwork.Interface` struct exposes `ipv6Address` and `ipv6Gateway`.  `vminitd` already
   injects an IPv6 default route when these fields are populated.

The only missing pieces are: (a) reading back the ULA prefix that vmnet assigned to each interface,
(b) deriving a per-pod ULA address from that prefix, (c) applying an `ip6 masquerade` chain in each
gateway VM, and (d) verifying the full path with a real-hardware e2e gate (T8).

### Scope

**In scope (this ADR):**
- Pod → external internet via IPv6 (egress only).
- AAAA resolution of external names through the existing CoreDNS forward path (ADR-0026 Corefile
  already forwards the root zone; CoreDNS itself can reach IPv4 upstreams for AAAA answers; no
  Corefile change is required for basic AAAA resolution).

**Explicitly out of scope (future work):**
- Service IPv6 ClusterIP / NodePort DNAT (dual-stack Service support).
- In-cluster client access to Pod or Service IPv6 endpoints.
- GUA direct assignment to Pods (structurally impossible: vmnet enforces ULA-only for guests).
- Per-pod IPv6 NodePort or LoadBalancer VIP.

## Decision

### D-1. ULA Prefix Read-back (`VmnetNetworkOwner` / `IPv6Deriver`)

A new `IPv6Deriver` pure function module derives a per-pod ULA address from the vmnet-assigned
prefix.  `VmnetNetworkOwner` reads back the prefix from `VmnetNetwork.Interface.ipv6Address` at
network-bring-up time and stores it as `ipv6Prefix: String?`.

**Address derivation rule**:

```
podIPv6 = <prefix>::<IPv4LastOctet>
```

Example: prefix `fd12:3456:789a:0001::/64`, pod IPv4 `10.100.0.42`
→ pod IPv6 `fd12:3456:789a:0001::2a`

The derivation is a pure function (`IPv6Deriver.deriveAddress(prefix:ipv4LastOctet:) -> String?`)
with no side effects, making it independently unit-testable.

The CoreDNS static pod (`.4`) and gateway VMs also receive ULA addresses derived by the same rule.

### D-2. Pod and Gateway VM IPv6 Address + Default Route Injection (`PodShimService`)

`PodShimService.bootVM` is updated to populate `VmnetNetwork.Interface.ipv6Address` and
`ipv6Gateway` when `ipv6Prefix` is non-nil.

- **Regular pod**: `ipv6Address = IPv6Deriver.deriveAddress(prefix, ipv4LastOctet)`,
  `ipv6Gateway = <gateway VM ULA address>` (so default route points at the gateway VM, mirroring
  the IPv4 design in ADR-0023 D-5).
- **Gateway VM itself**: `ipv6Address = <gateway ULA address>`, `ipv6Gateway = <vmnet bridge ULA>` (`.1`
  analog in the ULA prefix space — the vmnet bridge provides NAT66 outward).

`vminitd` already calls `routeAddDefault` for IPv6 when `ipv6Gateway` is set, so no vminitd changes
are required.

### D-3. Gateway VM: `table ip6 kanata_proxy6` for ip6 Masquerade (`GatewayVM` / `ProxyReconciler`)

A new nftables table is applied in each gateway VM alongside the existing `table ip kanata_proxy`:

```nft
table ip6 kanata_proxy6 {
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        masquerade
    }
}
```

This chain masquerades all outgoing IPv6 packets originating from Pod ULA addresses, translating the
ULA source to the gateway VM's own ULA before the packet exits to the vmnet bridge (which then
performs NAT66 to the host's GUA for external delivery).

The `forward` chain for IPv6 (equivalent to `ip_forward` in IPv4) must also be enabled:

```nft
table ip6 kanata_proxy6 {
    chain forward {
        type filter hook forward priority filter; policy accept;
    }
    chain postrouting { … }
}
```

**Isolation**: the IPv6 table is applied separately from `table ip kanata_proxy` to avoid any
risk of disrupting existing IPv4 ClusterIP DNAT rules (ADR-0005, ADR-0024).

### D-4. DNS: AAAA Resolution via Existing Forward Path (`HostDNSResolver`)

The ADR-0026 Corefile already has:

```
. {
    forward . <UPSTREAM...> { policy sequential }
    …
}
```

CoreDNS can return AAAA records received from the upstream (IPv4) resolvers — it does not need an
IPv6 transport path to answer AAAA queries.  `HostDNSResolver`'s upstream filter currently drops
IPv6 upstream addresses; this is correct and unchanged (the upstreams themselves are reached over
IPv4).

No Corefile or `HostDNSResolver` changes are required for basic external AAAA resolution.

### D-5. Degradation: `ipv6Prefix == nil` → IPv4-only (Zero Regression)

If `VmnetNetworkOwner` cannot read back a ULA prefix (vmnet returns nil, older API, or CI
environment without IPv6), `ipv6Prefix` remains `nil`.  In this case:

- `PodShimService.bootVM` leaves `ipv6Address` and `ipv6Gateway` unset (vminitd does not inject an
  IPv6 route).
- `ProxyReconciler` does not apply `table ip6 kanata_proxy6`.
- All existing IPv4 behavior is unchanged.

This makes the IPv6 egress feature an **additive, zero-regression enhancement**: clusters and CI
environments without IPv6 continue to work exactly as before.

## Consequences

### Positive

- Pods on macOS hosts with IPv6 connectivity can reach external IPv6 services (e.g. dual-stack CDN,
  IPv6-only APIs) directly, without requiring the remote server to also have an IPv4 address.
- AAAA records returned by CoreDNS for external names are now actionable (clients can connect to
  them).
- The `IPv6Deriver` pure-function design makes address derivation testable in isolation.
- No vmnet reservation cost: IPv6 addressing is layered on the existing single-reservation network
  (ADR-0022).

### Negative / Risks

- **vmnet NAT66 is unverified end-to-end**: the macOS `vmnet` framework documentation does not
  explicitly guarantee that ULA→GUA NAT66 is always active.  The e2e gate T8 (`e2e/e2e-multinode.sh`)
  is the definitive real-hardware verification.  Until T8 passes on real hardware, this ADR remains
  **Proposed**.
- **ULA prefix stability**: vmnet may assign a different ULA prefix on each `VmnetNetwork` creation.
  Derived addresses change across cluster restarts (pods are ephemeral, so this is acceptable).
- **Dual-stack application complexity**: applications that prefer IPv6 may bypass IPv4 ClusterIP
  paths that are currently well-tested.  Service dual-stack DNAT (out of scope) would be required
  for full dual-stack Service semantics.
- **NAT64 / 464XLAT not provided**: IPv4-only remote servers are not reachable via Pod IPv6
  addresses.  Pods retain IPv4 egress (T6) for IPv4-only destinations.
- **GUA direct assignment remains impossible**: vmnet's ULA-only policy for guests is a hard
  constraint; applications that require a GUA source address on the Pod NIC are not served by this
  design.

### Verification Gate

Real-hardware e2e gate **T8** in `e2e/e2e-multinode.sh`:

1. Pod has a ULA IPv6 address (`ip -6 addr` contains a `fd…` address).
2. Pod has an IPv6 default route (`ip -6 route` contains `default`).
3. Pod can reach an external IPv6 literal (e.g. `2606:4700:4700::1111`, Cloudflare DNS) via
   `ping -6` (or `ping6`).
4. Pod can resolve an external AAAA name and reach it (optional, best-effort in v1).

T8 is skippable in CI environments where the host has no IPv6 (`SKIP_IPV6=1` or auto-detected).
A skipped T8 emits an explicit warning and does not count as a failure.

Status upgrades to **Accepted** once T8 exits 0 on real hardware.
