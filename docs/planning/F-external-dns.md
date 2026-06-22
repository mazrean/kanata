# F-external-dns — External DNS resolution from Pods

Status: in progress (2026-06-22)
Lead design spec. All implementation agents follow this as the single source of truth.

## Problem

Pods can resolve cluster-internal names (`*.svc.cluster.local`) but NOT external
internet names (`google.com`). `nslookup google.com` returns NXDOMAIN.

## Root cause (confirmed, not speculative)

The CoreDNS Corefile (`KanataCommand.swift:prepareCoreDNSConfigDir`, the single
generation site) has **no `forward` directive**. It was intentionally removed during
the M7 "T3 fix" (ADR-0011) because at that time the gateway VM could not reach the
external internet, so forwarding to 8.8.8.8 timed out and made curl give up.

That constraint **no longer holds**. IP-level egress from VMs to the internet works
today, confirmed by:
- e2e Gate T6 (`e2e/e2e-multinode.sh:502-560`): pod `ping 1.1.1.1` succeeds.
- vmnet SHARED mode NAT (`VmnetSupport/VmnetNetworkOwner.swift:94`), `.1` = host bridge.
- blanket `masquerade` in gateway VM postrouting (`GatewayVM/ProxyReconciler.swift:37-40`).
- subnet 64.x bug is defended by read-back (`VmnetNetworkOwner.swift:129-140`).

So the ADR-0011 reasoning is stale. The fix is to restore external forwarding now that
egress works, pointing CoreDNS at a **reachable** upstream.

## Design

### 1. Upstream selection: discovered host DNS + public fallback

New module that discovers the macOS host's real upstream resolvers and produces a
filtered, ordered upstream list for CoreDNS.

- Primary: `SystemConfiguration` `SCDynamicStoreCopyValue("State:/Network/Global/DNS")`,
  read `ServerAddresses`. This reflects the live config (router/ISP/VPN), unlike
  `/etc/resolv.conf` which on macOS is just the mDNSResponder loopback.
- Fallback discovery: parse `scutil --dns` (`nameserver[N] : X.X.X.X`) using the existing
  `Process`+`Pipe` house pattern (`ClusterManager/LaunchdJobStatus.swift:95-122`).
- **Filtering (mandatory — loop & reachability safety):** drop
  - loopback (`127.0.0.0/8`, `::1`) — unreachable from the VM, and the classic loop trap.
  - link-local (`169.254/16`, `fe80::/10`).
  - the cluster DNS IP (`10.96.0.10`) and anything inside the pod/service subnets — loop trap.
  - IPv6 for now (VM IPv6 egress is unverified) — keep IPv4 only.
- **Always append public fallback** `1.1.1.1`, `8.8.8.8` at the END (deduped). With
  `policy sequential`, host resolvers are tried first; public is only reached if the host
  resolvers are unreachable/down. (A host resolver that *answers* NXDOMAIN is honored, not
  bypassed — correct.)
- If discovery yields nothing usable, the list is just `[1.1.1.1, 8.8.8.8]`.
- Compute ONCE at cluster start (Corefile is baked at start). Dynamic re-discovery on
  network change is out of scope; note it as future work.
- Structure code so the pure filtering/ordering logic is a free function separate from the
  SCDynamicStore syscall, so it is unit-testable without touching system state.

### 2. Corefile: two server blocks (avoid the ndots:5 tax)

Do NOT add a blanket `fallthrough` + `forward` to the single `.` block. With `ndots:5`
and the cluster search domains, `google.com` first generates
`google.com.<ns>.svc.cluster.local`, `google.com.svc.cluster.local`,
`google.com.cluster.local` — if those fall through to `forward`, every external lookup
fires 3 wasted external NXDOMAIN queries. Instead, answer cluster-suffixed names
authoritatively & locally (fast NXDOMAIN), and forward only the root zone. This mirrors
how real CoreDNS scopes the `kubernetes` plugin to `cluster.local` and forwards in `.`.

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

- First block is authoritative for `cluster.local` (+ reverse). A cluster-suffixed name
  not in `cluster.hosts` → NO `fallthrough` → fast local NXDOMAIN, never forwarded.
- `google.com.` matches `.` → `forward` → real answer.
- `<UPSTREAM...>` is the space-joined filtered upstream list from §1.
- `loop` plugin is intentionally OMITTED: we forward to explicit, filtered, non-self IPs
  (never via resolv.conf inheritance), so the resolv.conf self-reference loop that `loop`
  exists to catch cannot occur; and `loop`'s failure mode (crash the entire resolver →
  total DNS outage incl. cluster DNS that works today) is worse than the bug it guards.
  Loop safety is instead guaranteed by the §1 upstream filter. Document this in the code.
- Keep `cache 30` in both blocks for negative (NXDOMAIN) caching of the ndots fan-out.

### 3. No change to Pod resolv.conf / DNAT / kube-dns Service

Pods keep `nameserver 10.96.0.10` + cluster search domains + `ndots:5`. The DNAT
`10.96.0.10:53 → coreDNSIP:53` and the selector-less `kube-dns` Service stay as-is.
The fix is entirely CoreDNS-Corefile-side plus the host-DNS discovery module.

## Risks to verify during implementation

- **CoreDNS pod egress**: CoreDNS is a control-plane static pod at `podSubnet.4`. Confirm
  its default route reaches the gateway VM / vmnet NAT exactly like a regular pod (T6
  proved a *worker* pod; CoreDNS must follow the same PodRuntime egress path). The e2e
  test will catch a regression, but verify the routing intent in code.
- **musl vs glibc**: do not lower pod-side `ndots`; rely on local fast-NXDOMAIN + cache.

## Deliverables

1. `HostDNSResolver` module: discovery (SCDynamicStore + scutil fallback) + pure filter fn.
2. Rework `prepareCoreDNSConfigDir` to build the two-block Corefile with injected upstream.
3. Unit tests: filter fn (loopback/link-local/cluster-IP/IPv6/dedup/fallback) + Corefile
   builder (contains two blocks, forward with expected upstreams, no loopback, no loop plugin).
4. e2e: a pod resolves an external name (e.g. `nslookup`/`getent hosts example.com`).
5. Docs: ADR for external DNS; update `docs/design/coredns-static-pod.md`; replace the stale
   "deferred to M8 / forward omitted" comment in `KanataCommand.swift`.

## Verification gate

`swift build` green; new unit tests green; full existing test suite no regressions; e2e
external-DNS test PASS on real hardware (manual, by lead/user).
