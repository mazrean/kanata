# ADR-0026 — External DNS resolution from Pods (CoreDNS forward restore)

- Status: Accepted (2026-06-22)
- Date: 2026-06-22
- Deciders: mazrean
- Supersedes: "CoreDNS forward Removal (T3 fix)" section in ADR-0011
- Related: ADR-0011 (gateway VM netns), ADR-0016 (CoreDNS static pod), ADR-0024 (ingress)

## Context

Pods can resolve cluster-internal names (`*.svc.cluster.local`) but external names
(`google.com`, `example.com`) return NXDOMAIN.

**Root cause**: the CoreDNS Corefile has no `forward` directive. It was intentionally
removed in the M7 T3 fix (ADR-0011 "CoreDNS forward Removal") because at that time the
gateway VM's default route pointed to itself (`.1`) and could not reach the internet —
forwarding to `8.8.8.8` timed out and caused curl to fail with exit code 6.

**That constraint no longer holds.** IP-level egress from VMs to the external internet
works today, confirmed by:

- e2e Gate T6 (`e2e/e2e-multinode.sh:502-560`): pod `ping 1.1.1.1` succeeds.
- vmnet SHARED mode NAT (`VmnetSupport/VmnetNetworkOwner.swift:94`): host acts as NAT bridge.
- Blanket `masquerade` in gateway VM postrouting (`GatewayVM/ProxyReconciler.swift:37-40`).
- Subnet read-back defence (`VmnetNetworkOwner.swift:129-140`) prevents the 64.x bug
  from silently breaking routing.

The ADR-0011 reasoning is therefore stale. External DNS forwarding can be restored
safely, provided the upstream list is reachable and loop-free.

## Decision

### 1. Upstream selection: discovered host DNS + public fallback

A new `HostDNSResolver` module discovers the macOS host's live upstream resolvers at
cluster-start time and produces a filtered, ordered upstream list for the Corefile.

**Discovery** (tried in order):
1. `SystemConfiguration` `SCDynamicStoreCopyValue("State:/Network/Global/DNS")` →
   `ServerAddresses` array. Reflects the live resolver (router/ISP/VPN).
2. Fallback: parse `scutil --dns` (`nameserver[N] : X.X.X.X`) using the existing
   `Process`+`Pipe` house pattern (`ClusterManager/LaunchdJobStatus.swift:95-122`).

**Filtering (mandatory — loop and reachability safety)**: drop
- loopback (`127.0.0.0/8`, `::1`) — unreachable from inside a VM; classic loop trap.
- link-local (`169.254.0.0/16`, `fe80::/10`).
- cluster DNS IP (`10.96.0.10`) and anything in pod/service subnets — loop trap.
- IPv6 (VM IPv6 egress is unverified) — keep IPv4 only for now.

**Fallback**: always append `1.1.1.1`, `8.8.8.8` at the end (deduped). With
`policy sequential`, host resolvers are tried first; the public fallback
(`1.1.1.1`/`8.8.8.8`) is reached **only when the host resolvers are unreachable/down
(health probe failure)**. If a host resolver *answers* with SERVFAIL/REFUSED/NXDOMAIN,
CoreDNS does **not** fail over to the next upstream — that answer is honored.
**Known limitation**: under split-horizon DNS (e.g. a VPN whose internal resolver does
not answer external names), external resolution will not work, because the reachable
internal resolver answers (with NXDOMAIN) and the public fallback is never consulted.

If discovery yields nothing usable, the list is `[1.1.1.1, 8.8.8.8]`.

The pure filtering/ordering logic is a free function, separate from the `SCDynamicStore`
syscall, for unit testability without touching system state.

Discovery runs once at cluster start; the Corefile is baked at that time.
Dynamic re-discovery on network change is out of scope (noted below as future work).

### 2. Corefile: two server blocks

Do NOT add `fallthrough` + `forward` to a single `.` block. With `ndots:5` and cluster
search domains, `google.com` first generates `google.com.<ns>.svc.cluster.local`, etc.
If those fall through to `forward`, every external lookup fires 3 unnecessary external
NXDOMAIN queries. The correct pattern — mirroring upstream CoreDNS — is: answer
cluster-suffixed names authoritatively (fast local NXDOMAIN if absent), and forward
only the root zone.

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

`<UPSTREAM...>` is the space-joined filtered list from §1.

**`loop` plugin is intentionally omitted.** The `loop` plugin exists to detect
resolv.conf self-reference loops (CoreDNS → system resolver → CoreDNS). We forward to
explicit, filtered, non-self IPs — never via resolv.conf inheritance — so such a loop
is structurally impossible. Moreover, `loop`'s failure mode (crash the entire CoreDNS
process → total DNS outage including cluster DNS that currently works) is worse than the
bug it guards. Loop safety is provided instead by the §1 upstream filter (which drops
loopback and cluster addresses).

### 3. No change to Pod resolv.conf, DNAT, or kube-dns Service

Pods keep `nameserver 10.96.0.10` + cluster search domains + `ndots:5`. The DNAT
`10.96.0.10:53 → coreDNSIP:53` and the selector-less `kube-dns` Service are unchanged.
The fix is entirely CoreDNS-Corefile-side plus the `HostDNSResolver` module.

## Consequences

- Pods can now resolve external names (`nslookup example.com` succeeds).
- The existing cluster DNS path for `*.svc.cluster.local` is unchanged; `cluster.local`
  block answers authoritatively without touching the forward path.
- `cache 30` in both blocks provides negative (NXDOMAIN) caching of the ndots fan-out.
- **Reverse DNS (PTR) for external IPs returns NXDOMAIN.** `in-addr.arpa`/`ip6.arpa` are
  owned by the authoritative `cluster.local` block and are not forwarded, so PTR lookups
  for public addresses are not resolved. Cluster-internal PTR records are retained.
- CoreDNS is a control-plane static pod at `podSubnet.4` (ADR-0016); its egress path to
  the internet is the same vmnet NAT path used by regular pods (T6 proven for worker pods;
  code must confirm CoreDNS follows the same `PodRuntime` egress path).
- Discovery runs once at startup. If the host changes resolver configuration (VPN
  connect/disconnect, network switch), the Corefile is not updated until the next kanata
  restart. **Dynamic re-discovery on network change is deferred to future work.**
- IPv6 egress from VMs is unverified; IPv6 upstreams are filtered out for now.
  **IPv6 egress is deferred to future work.**
