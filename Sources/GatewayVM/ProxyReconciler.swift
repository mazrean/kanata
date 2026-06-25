import Foundation
import Logging
import SwiftkubeModel  // core.v1.Service / IntOrString dependency remains on SwiftkubeModel

// MARK: - ProxyReconciler

/// Actor that computes an nft ruleset from the Service + EndpointSlice cache and pushes it to GatewayControl.
///
/// Targets: Services of type ClusterIP / NodePort / LoadBalancer × Ready endpoints.
/// Out of scope (deferred): ExternalName / sessionAffinity / headless / topology.
///
/// DNS special case: a Service whose clusterIP matches clusterDNS (typically 10.96.0.10)
/// does not generate endpoint-based DNAT; instead it generates a fixed DNAT to coreDNSIP:53.
/// This delivers queries to the CoreDNS static pod (podSubnet.4).
///
/// NodePort/LoadBalancer extensions:
///   NodePort     : Generates DNAT for the nodePort range (30000-32767).
///                  daddr is not pinned to a specific gateway IP, to preserve the invariant that
///                  all gateways share the same ruleset.
///                  The rule matches purely on port (no daddr condition). In kanata the gateway
///                  VM is the pods' default route, and the node's InternalIP is the macOS host's
///                  en0 address — not an address local to the gateway VM. A `fib daddr type local`
///                  condition would reject this traffic, making NodePort unreachable from pods.
///                  The nodePort range (30000-32767) is reserved by Kubernetes and does not
///                  conflict with normal external ports in practice.
///   LoadBalancer : Generates clusterIP DNAT (same as ClusterIP) + nodePort DNAT + VIP DNAT.
///                  VIPs are read from `status.loadBalancer.ingress[].ip`.
///                  If status is absent or empty, the VIP rules are skipped and will be added on the
///                  next reconcile once status is populated.
///
/// nft ruleset format (atomic, self-contained replace idiom):
/// ```
/// table ip kanata_proxy
/// delete table ip kanata_proxy
/// table ip kanata_proxy {
///     chain prerouting {
///         type nat hook prerouting priority -100; policy accept;
///         # <VIP> <proto> dport <port> → gate on ct state new, DNAT to endpoint via numgen inc (round-robin)
///         ip daddr <VIP> tcp dport <svcPort> ct state new dnat to numgen inc mod 1 map { 0 : <ep>:<targetPort> }
///     }
///     chain postrouting {
///         type nat hook postrouting priority 100; policy accept;
///         masquerade
///     }
/// }
/// ```
/// The first two lines (create→delete) clear old rules within a single `nft -f` transaction.
/// A complete table/chain skeleton is always emitted even when there are zero Services.
public actor ProxyReconciler {

    // MARK: Dependencies

    /// The set of gateways to which the nft ruleset is pushed (ADR-0023 D-5 fan-out).
    /// Single-node: one element. Multi-node: N elements (GatewayVM per node).
    private let gatewayControls: [any GatewayControl]
    private let clusterDNS: String   // e.g. "10.96.0.10"
    private let coreDNSIP: String    // e.g. "192.168.210.4" (podSubnet.4)
    private let logger: Logger

    // MARK: - Idempotency cache

    /// The ruleset string passed to applyNftRuleset on the previous call.
    /// If the next reconcile produces an identical string, the gRPC exec is skipped.
    /// nil on first call — always apply.
    /// Even with N fan-out targets, the generated ruleset is identical across all gateways,
    /// so a single cached value is sufficient.
    private var lastAppliedRuleset: String? = nil

    // MARK: - init

    /// - Parameters:
    ///   - gatewayControls: Gateways to which the nft ruleset is pushed. Applied concurrently to all.
    ///   - clusterDNS: ClusterIP of the cluster DNS (default: `10.96.0.10`).
    ///     Services whose clusterIP matches this address do not get endpoint-based DNAT;
    ///     instead they get a fixed DNAT to `coreDNSIP:53`.
    ///   - coreDNSIP: Fixed IP of the CoreDNS static pod (podSubnet .4, e.g. `192.168.210.4`).
    ///     Used as the DNAT destination for clusterDNS traffic.
    ///   - logger: Logger.
    public init(
        gatewayControls: [any GatewayControl],
        clusterDNS: String = "10.96.0.10",
        coreDNSIP: String,
        logger: Logger
    ) {
        self.gatewayControls = gatewayControls
        self.clusterDNS = clusterDNS
        self.coreDNSIP = coreDNSIP
        self.logger = logger
    }

    // MARK: - Reconcile

    /// Receives a full snapshot of Services and EndpointSlices, computes the nft ruleset, and pushes it.
    ///
    /// Reconcile uses an atomic replace strategy: it receives a full set every time and
    /// recomputes the entire ruleset from scratch. No diff is computed; `nft -f` always
    /// overwrites all rules.
    ///
    /// Idempotency skip: if the generated ruleset string is identical to the last applied string,
    /// `applyNftRuleset` (gRPC exec to GatewayVM) is skipped.
    /// The comparison key is the **output** (generated ruleset string), not the input snapshot.
    /// Input comparison would risk false positives/negatives due to map key ordering, so output
    /// comparison is used instead.
    /// On the first call (lastAppliedRuleset == nil) the ruleset is always applied.
    public func reconcile(
        services: [String: core.v1.Service],
        endpointSlices: [String: RawEndpointSlice]
    ) async {
        let ruleset = buildNftRuleset(services: services, endpointSlices: endpointSlices)

        // Idempotency skip: omit apply if the ruleset is identical to the last applied one.
        // All gateways receive the same ruleset, so a single cached string is sufficient.
        if ruleset == lastAppliedRuleset {
            logger.debug("ProxyReconciler: nft ruleset unchanged, skipping apply")
            return
        }

        // Concurrently apply to all N gateways (ADR-0023 D-5 fan-out).
        // If any gateway fails, the cache is not updated so all gateways will be retried on the next reconcile.
        let ruleCount = ruleset.components(separatedBy: "\n").count
        var applyFailed = false
        await withTaskGroup(of: (String, Error?).self) { group in
            for gw in gatewayControls {
                let gwRef = gw
                group.addTask {
                    do {
                        try await gwRef.applyNftRuleset(ruleset)
                        return ("", nil)
                    } catch {
                        return ("\(error)", error)
                    }
                }
            }
            for await (errMsg, err) in group {
                if err != nil {
                    applyFailed = true
                    logger.error("ProxyReconciler: failed to apply nft ruleset to a gateway",
                                 metadata: ["error": .string(errMsg)])
                }
            }
        }

        if !applyFailed {
            lastAppliedRuleset = ruleset
            logger.info("ProxyReconciler: nft ruleset applied to all gateways",
                        metadata: [
                            "gateways": .stringConvertible(gatewayControls.count),
                            "rules": .stringConvertible(ruleCount),
                        ])
        }
    }

    // MARK: - nft ruleset generation

    /// Generates an nft ruleset string from Services and EndpointSlices.
    ///
    /// - Parameter services: Cache snapshot of UID → Service
    /// - Parameter endpointSlices: Cache snapshot of UID → EndpointSlice
    /// - Returns: Full ruleset text suitable for piping to `nft -f -`
    public func buildNftRuleset(
        services: [String: core.v1.Service],
        endpointSlices: [String: RawEndpointSlice]
    ) -> String {
        var preroutingRules: [String] = []

        // Group EndpointSlices by the kubernetes.io/service-name label.
        // Key: "<namespace>/<service-name>"
        var slicesByService: [String: [RawEndpointSlice]] = [:]
        for slice in endpointSlices.values {
            guard
                let ns = slice.metadata.namespace,
                let svcName = slice.metadata.labels?["kubernetes.io/service-name"]
            else { continue }
            let key = "\(ns)/\(svcName)"
            slicesByService[key, default: []].append(slice)
        }

        for svc in services.values {
            guard
                let ns = svc.metadata?.namespace,
                let name = svc.metadata?.name,
                let spec = svc.spec,
                // nil is treated as ClusterIP; NodePort and LoadBalancer are also included.
                // ExternalName is excluded (cases where clusterIP is "None" or empty are filtered below).
                spec.type == "ClusterIP" || spec.type == nil
                    || spec.type == "NodePort" || spec.type == "LoadBalancer",
                let clusterIP = spec.clusterIP,
                !clusterIP.isEmpty,
                clusterIP != "None"                              // exclude headless services
            else { continue }

            let svcType = spec.type ?? "ClusterIP"

            // clusterDNS does not get endpoint-based DNAT; it uses a fixed DNAT to coreDNSIP:53.
            // The CoreDNS static pod (podSubnet.4) has a fixed IP within the vmnet segment, so
            // UDP/TCP port 53 is reachable from the GatewayVM root netns (same path as ADR-0014 option B).
            // ct state new gates only new connections; established/related are handled by conntrack.
            if clusterIP == clusterDNS {
                preroutingRules.append(
                    "        ip daddr \(clusterDNS) udp dport 53 ct state new dnat to \(coreDNSIP):53"
                )
                preroutingRules.append(
                    "        ip daddr \(clusterDNS) tcp dport 53 ct state new dnat to \(coreDNSIP):53"
                )
                continue
            }

            let svcKey = "\(ns)/\(name)"
            let slices = slicesByService[svcKey] ?? []

            // Collect Ready IPv4 endpoint addresses.
            let readyAddresses: [String] = slices.flatMap { (slice: RawEndpointSlice) -> [String] in
                guard slice.addressType == "IPv4" else { return [] }
                return slice.endpoints.flatMap { ep -> [String] in
                    // conditions.ready == nil is interpreted as "true" per the K8s spec.
                    guard ep.conditions?.ready != false else { return [] }
                    return ep.addresses
                }
            }

            guard !readyAddresses.isEmpty else { continue }

            // VIPs for LoadBalancer: collect from status.loadBalancer.ingress[].ip.
            // If status is absent or empty, skip (ServiceStatusReconciler will populate it later).
            let loadBalancerVIPs: [String]
            if svcType == "LoadBalancer" {
                loadBalancerVIPs = svc.status?.loadBalancer?.ingress?.compactMap { $0.ip } ?? []
            } else {
                loadBalancerVIPs = []
            }

            // Generate rules for each Service port.
            let ports = spec.ports ?? []
            for svcPort in ports {
                let port = svcPort.port
                let protoStr = (svcPort.protocol ?? "TCP").lowercased()
                guard protoStr == "tcp" || protoStr == "udp" else {
                    // Protocols such as SCTP are outside the scope of nft rule generation and are skipped.
                    // A warning is logged to avoid silent skips.
                    logger.warning("ProxyReconciler: skipping port with unsupported protocol",
                                   metadata: [
                                       "proto": .string(protoStr),
                                       "port": .stringConvertible(svcPort.port),
                                   ])
                    continue
                }

                // targetPort: resolved by matching on name in the EndpointSlice port list.
                // EndpointSlice ports[].name corresponds to Service.ports[].name.
                let targetPort = resolveTargetPort(
                    svcPortName: svcPort.name,
                    svcTargetPort: svcPort.targetPort,
                    slices: slices,
                    proto: protoStr
                )

                guard let targetPort else { continue }

                // 1. clusterIP DNAT: common to ClusterIP / NodePort / LoadBalancer.
                //    ip daddr <clusterIP> <proto> dport <port> → DNAT to endpoints
                let clusterIPRules = buildDNATRule(
                    clusterIP: clusterIP,
                    proto: protoStr,
                    svcPort: port,
                    endpoints: readyAddresses,
                    targetPort: targetPort
                )
                preroutingRules.append(contentsOf: clusterIPRules)

                // 2. NodePort DNAT: when nodePort is set for NodePort / LoadBalancer.
                //    <proto> dport <nodePort> without daddr → DNAT to endpoints.
                //    daddr is not pinned to a specific gateway IP to preserve the all-gateways-same-ruleset invariant.
                //    The nodePort range (30000-32767) never conflicts with clusterIP ports.
                if (svcType == "NodePort" || svcType == "LoadBalancer"),
                   let nodePort = svcPort.nodePort, nodePort > 0 {
                    let nodePortRules = buildNodePortDNATRule(
                        proto: protoStr,
                        nodePort: nodePort,
                        endpoints: readyAddresses,
                        targetPort: targetPort
                    )
                    preroutingRules.append(contentsOf: nodePortRules)
                }

                // 3. VIP DNAT: LoadBalancer only, when VIPs are present in status.
                //    ip daddr <VIP> <proto> dport <port> → DNAT to endpoints.
                //    When multiple VIPs exist, a separate rule is generated for each.
                for vip in loadBalancerVIPs {
                    let vipRules = buildDNATRule(
                        clusterIP: vip,
                        proto: protoStr,
                        svcPort: port,
                        endpoints: readyAddresses,
                        targetPort: targetPort
                    )
                    preroutingRules.append(contentsOf: vipRules)
                }
            }
        }

        return formatRuleset(preroutingRules: preroutingRules)
    }

    // MARK: - Private helpers

    /// Resolves the targetPort (Int) from an EndpointSlice's ports list.
    ///
    /// EndpointSlice port entries correspond to Service ports[].name.
    /// The actual container port is EndpointSlice port.port.
    private func resolveTargetPort(
        svcPortName: String?,
        svcTargetPort: IntOrString?,
        slices: [RawEndpointSlice],
        proto: String
    ) -> Int32? {
        // Delegate the matching/fallback logic to the shared, logger-free EndpointPortResolver
        // (same module). It performs identical name-matching (step 1) and numeric fallback (step 2),
        // returning nil on the unresolved-named-port case (step 3) which we log below.
        if let resolved = EndpointPortResolver.resolve(
            svcPortName: svcPortName,
            svcTargetPort: svcTargetPort,
            slices: slices,
            proto: proto
        ) {
            return resolved
        }

        // Reaching here means targetPort is a named string (e.g. "http") AND no matching entry
        // was found in any EndpointSlice port list. Named targetPorts ARE supported: in normal
        // operation kube-controller-manager resolves them against the backing pods'
        // container.ports[].name and publishes the resolved integer in EndpointSlice.ports[].port
        // (matched by name in step 1 above). So a miss here is not a "named ports are unsupported"
        // situation — it almost always means the EndpointSlice for this Service has not yet been
        // reconciled/propagated (transient). The rule is correctly deferred until the slice arrives;
        // a subsequent reconcile will pick it up. A persistent miss would indicate a genuine
        // misconfiguration (no container port with that name). A warning is logged for visibility.
        logger.warning("ProxyReconciler: named targetPort not yet resolved in EndpointSlice, deferring rule",
                       metadata: [
                           "svcPortName": .string(svcPortName ?? "(nil)"),
                           "svcTargetPort": .string(svcTargetPort.map { "\($0)" } ?? "(nil)"),
                           "proto": .string(proto),
                       ])
        return nil
    }

    /// Generates the DNAT rule strings for a single port mapping.
    ///
    /// Single endpoint: returns one element: `ct state new dnat to <ep>:<port>`.
    ///
    /// Multiple endpoints: returns N+1 elements for mark-based round-robin.
    ///   [0]   `ct state new meta mark set numgen inc mod N`
    ///         — Sets mark to 0..N-1 for new connections only (once per connection).
    ///   [1..N] `ct state new meta mark <i> dnat to <ep_i>:<port>`
    ///         — DNATs to the corresponding backend based on the mark value.
    ///
    /// The `dnat to numgen map {...}` form does not distribute per-connection on the gateway VM
    /// (confirmed by measurement in spike-gw-diag, even with ct state new).
    /// The two-stage numgen → mark → per-mark dnat pattern achieved 5/5 distribution in test1
    /// (see ADR-0011 follow-up).
    private func buildDNATRule(
        clusterIP: String,
        proto: String,
        svcPort: Int32,
        endpoints: [String],
        targetPort: Int32
    ) -> [String] {
        let prefix = "        ip daddr \(clusterIP) \(proto) dport \(svcPort) ct state new"

        if endpoints.count == 1 {
            return ["\(prefix) dnat to \(endpoints[0]):\(targetPort)"]
        }

        // Mark-based round-robin: N+1 rules.
        // 1. mark set: numgen inc sets mark to 0..N-1 (ct state new = new connections only).
        // 2. per-mark dnat: forward to the backend corresponding to the mark value.
        let n = endpoints.count
        var rules: [String] = []
        rules.append("\(prefix) meta mark set numgen inc mod \(n)")
        for (i, ep) in endpoints.enumerated() {
            rules.append("\(prefix) meta mark \(i) dnat to \(ep):\(targetPort)")
        }
        return rules
    }

    /// Generates nodePort DNAT rule strings for NodePort / LoadBalancer.
    ///
    /// Unlike `buildDNATRule`, uses port-only matching (no `ip daddr` and no `fib daddr type local`).
    ///
    /// Why `fib daddr type local` was removed:
    ///   In kanata the gateway VM is the pods' default route, and the node's InternalIP
    ///   (reported to the K8s API) is the macOS host's en0 address — NOT an address assigned
    ///   to the gateway VM's eth0. When a pod sends traffic to `<nodeInternalIP>:<nodePort>`,
    ///   the packet transits the gateway VM's prerouting chain with daddr set to the host IP.
    ///   `fib daddr type local` would not match (the host IP is not local to the gateway VM),
    ///   making NodePort unreachable from pods.
    ///
    ///   The nodePort range (30000-32767) is reserved by Kubernetes and is extremely unlikely
    ///   to collide with legitimate external service ports. In a development/local environment
    ///   the trade-off (rare false-positive DNAT on the nodePort range) is acceptable.
    ///
    /// Single endpoint:
    ///   `<proto> dport <nodePort> ct state new dnat to <ep>:<targetPort>`
    /// Multiple endpoints: mark-based round-robin (N+1 elements) — same approach as buildDNATRule.
    private func buildNodePortDNATRule(
        proto: String,
        nodePort: Int32,
        endpoints: [String],
        targetPort: Int32
    ) -> [String] {
        // Port-only match: DNAT all traffic on the nodePort regardless of destination IP.
        // The node's InternalIP (macOS host en0) is not local to the gateway VM, so
        // `fib daddr type local` would reject pod→nodePort traffic. The reserved nodePort
        // range (30000-32767) makes false-positive DNAT on external traffic negligible.
        let prefix = "        \(proto) dport \(nodePort) ct state new"

        if endpoints.count == 1 {
            return ["\(prefix) dnat to \(endpoints[0]):\(targetPort)"]
        }

        // Mark-based round-robin: N+1 rules.
        let n = endpoints.count
        var rules: [String] = []
        rules.append("\(prefix) meta mark set numgen inc mod \(n)")
        for (i, ep) in endpoints.enumerated() {
            rules.append("\(prefix) meta mark \(i) dnat to \(ep):\(targetPort)")
        }
        return rules
    }

    /// Formats a list of prerouting rules into a complete nft ruleset string.
    ///
    /// Uses the atomic, self-contained replace idiom:
    ///   1. `table ip kanata_proxy`           — no-op creation if the table does not exist
    ///   2. `delete table ip kanata_proxy`    — reliably delete it to clear old rules
    ///   3. `table ip kanata_proxy { ... }`   — redefine with the new ruleset
    ///
    /// `nft -f` processes the file as a single transaction, making the whole operation atomic.
    /// Safe even on first apply when the table does not yet exist.
    /// A complete table including prerouting/postrouting chains is always emitted, even with zero Services.
    ///
    /// An independent `table ip6 kanata_proxy6` block is appended for IPv6 egress masquerade (SNAT).
    /// It is always emitted; it is harmless in environments without IPv6 traffic.
    /// The IPv4 block is left fully intact.
    private func formatRuleset(preroutingRules: [String]) -> String {
        var lines: [String] = []

        // ── IPv4 table (unchanged) ────────────────────────────────────────────
        // Phase 1: ensure the table exists (prevents a delete error if it is absent)
        lines.append("table ip kanata_proxy")
        // Phase 2: delete existing rules for a clean slate
        lines.append("delete table ip kanata_proxy")
        // Phase 3: redefine with the new ruleset
        lines.append("table ip kanata_proxy {")
        lines.append("    chain prerouting {")
        lines.append("        type nat hook prerouting priority -100; policy accept;")
        for rule in preroutingRules {
            lines.append(rule)
        }
        lines.append("    }")
        lines.append("    chain postrouting {")
        lines.append("        type nat hook postrouting priority 100; policy accept;")
        lines.append("        masquerade")
        lines.append("    }")
        lines.append("}")

        // ── IPv6 table: egress masquerade (SNAT) only ─────────────────────────
        // Mirrors the atomic replace idiom used for the IPv4 table.
        // No prerouting chain is emitted — Service DNAT for IPv6 ClusterIP is out of scope.
        // Safe in environments without IPv6: the chain fires only when IPv6 packets are present.
        lines.append("table ip6 kanata_proxy6")
        lines.append("delete table ip6 kanata_proxy6")
        lines.append("table ip6 kanata_proxy6 {")
        lines.append("    chain postrouting {")
        lines.append("        type nat hook postrouting priority 100; policy accept;")
        lines.append("        masquerade")
        lines.append("    }")
        lines.append("}")

        return lines.joined(separator: "\n")
    }
}
