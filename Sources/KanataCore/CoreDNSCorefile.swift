// MARK: - CoreDNS Corefile builder

/// Builds the two-block CoreDNS Corefile for kanata clusters.
///
/// Block 1 — authoritative for `cluster.local` (+ reverse zones).
///   `cluster.local`-suffixed names that are absent from `cluster.hosts` yield a
///   fast local NXDOMAIN and are **never** forwarded — this eliminates the ndots:5
///   fan-out tax (3 wasted upstream queries per external lookup).
///
/// Block 2 — catch-all `.` forwarded to the filtered upstream list from §1.
///   Uses `policy sequential` so host resolvers are tried first. The public fallbacks
///   (`1.1.1.1`, `8.8.8.8`) are reached ONLY when the preceding host resolvers are
///   unreachable/down (i.e. CoreDNS's health probe marks them unhealthy). They are NOT
///   reached on a SERVFAIL/REFUSED response: a host resolver that *answers* — even with
///   an error rcode — is honored and there is no failover to the next upstream. This is
///   a known limitation in split-horizon environments where the host resolver returns
///   REFUSED for public names.
///
/// The `loop` plugin is intentionally OMITTED.
/// Rationale (from F-external-dns.md §2): we forward to explicit, filtered,
/// non-self IPs and never inherit resolv.conf, so the resolv.conf self-reference
/// loop that `loop` exists to catch cannot occur here.  More importantly, `loop`'s
/// failure mode — crashing the entire CoreDNS process — causes a total DNS outage
/// (including cluster-internal DNS that works today), which is worse than the edge
/// case it guards against.  Loop safety is guaranteed upstream by `filterUpstreamDNS`.
///
/// - Parameter upstreams: Ordered, filtered list of upstream resolver IPs (e.g.
///   `["192.168.1.1", "1.1.1.1", "8.8.8.8"]`).  Must not be empty; callers
///   should use `resolveUpstreamDNS(...)` which always appends public fallbacks.
/// - Returns: A complete Corefile as a `String`, ready to write to disk.
public func buildCoreDNSCorefile(upstreams: [String]) -> String {
    // An empty list would emit `forward .  {` (no target) — an invalid Corefile that
    // crashes CoreDNS at load. Callers must pass at least one upstream; resolveUpstreamDNS
    // guarantees this by always appending public fallbacks.
    precondition(!upstreams.isEmpty, "buildCoreDNSCorefile requires at least one upstream")
    let upstreamList = upstreams.joined(separator: " ")
    // Note: `fallthrough` is intentionally ABSENT from the `hosts` block.
    // musl libc (used in Alpine / distroless images) treats a SERVFAIL returned by a CoreDNS
    // block as fatal and stops search-domain traversal entirely.  When `fallthrough` is present,
    // names not found in cluster.hosts fall through to an inner catch-all that has no authority
    // and returns SERVFAIL, breaking all external DNS resolution for musl-based Pods.
    // Without `fallthrough`, an absent name produces an immediate NXDOMAIN, which musl handles
    // correctly and which causes the resolver to try the next search domain / catch-all block.
    return """
        cluster.local in-addr.arpa ip6.arpa {
            hosts /etc/coredns/cluster.hosts {
                ttl 30
                reload 5s
            }
            cache 30
            errors
        }
        . {
            forward . \(upstreamList) {
                max_concurrent 1000
                policy sequential
            }
            cache 30
            errors
            log . {class error}
        }
        """
}
