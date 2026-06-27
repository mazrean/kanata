import Foundation
import Logging
import SwiftkubeModel

// MARK: - DnsZoneReconciler

/// Actor that generates CoreDNS zone data from the Service cache and pushes it to GatewayControl.
///
/// Records generated:
/// - `<svc>.<ns>.svc.cluster.local` → ClusterIP  (for ClusterIP / NodePort / LoadBalancer services)
/// - `<svc>.<ns>.svc.cluster.local` → each ready endpoint IP  (for headless services, clusterIP == "None")
///
/// Short names (e.g. `<svc>.<ns>`) are not emitted on the CoreDNS side because the Pod's
/// resolv.conf `search` domains expand them on the client side.
///
/// kube-dns (10.96.0.10) is included as an ordinary ClusterIP Service, so no special handling
/// is needed; it is generated automatically when present in the Service cache.
///
/// Out of scope (deferred): SRV records / PTR records / ExternalName.
///
/// Output format: /etc/hosts-compatible format read by the CoreDNS `hosts` plugin (full replace, idempotent).
/// The CoreDNS Corefile side accepts it with: `hosts /etc/coredns/cluster.hosts { ttl 30; reload 5s }` (no fallthrough).
/// ```
/// 10.96.1.1 my-svc.default.svc.cluster.local
/// 10.96.1.2 other-svc.kube-system.svc.cluster.local
/// 192.168.64.5 headless-svc.default.svc.cluster.local
/// 192.168.64.6 headless-svc.default.svc.cluster.local
/// ```
public actor DnsZoneReconciler {

    // MARK: Dependencies

    private let gatewayControl: any GatewayControl
    private let clusterDomain: String
    private let logger: Logger

    // MARK: - init

    /// - Parameters:
    ///   - gatewayControl: Destination for zone data
    ///   - clusterDomain: Cluster domain name (default: `cluster.local`)
    ///   - logger: Logger
    public init(
        gatewayControl: any GatewayControl,
        clusterDomain: String = "cluster.local",
        logger: Logger
    ) {
        self.gatewayControl = gatewayControl
        self.clusterDomain = clusterDomain
        self.logger = logger
    }

    // MARK: - Reconcile

    /// Receives Service and EndpointSlice snapshots, computes DNS zone data, and pushes it.
    ///
    /// Uses atomic full-replace: receives the full set every time and recomputes the entire content.
    /// Calls applyDNSZone with the regenerated data regardless of whether a Service was added, modified, or deleted.
    public func reconcile(
        services: [String: core.v1.Service],
        endpointSlices: [String: RawEndpointSlice] = [:]
    ) async {
        let zoneData = buildZoneData(services: services, endpointSlices: endpointSlices)
        do {
            try await gatewayControl.applyDNSZone(zoneData)
            logger.info(
                "DnsZoneReconciler: DNS zone applied",
                metadata: ["records": .stringConvertible(countRecords(zoneData))])
        } catch {
            logger.error(
                "DnsZoneReconciler: failed to apply DNS zone",
                metadata: ["error": .string("\(error)")])
        }
    }

    // MARK: - Zone data generation

    /// Generates CoreDNS hosts-format zone data from Service and EndpointSlice snapshots.
    ///
    /// - Parameters:
    ///   - services: Cache snapshot of UID → Service
    ///   - endpointSlices: Cache snapshot of UID → RawEndpointSlice (used for headless service DNS)
    /// - Returns: /etc/hosts-compatible string suitable for the CoreDNS `hosts` plugin
    public func buildZoneData(
        services: [String: core.v1.Service],
        endpointSlices: [String: RawEndpointSlice] = [:]
    ) -> String {
        // Build a lookup: (namespace, serviceName) → [ready endpoint IPs] from EndpointSlices.
        // EndpointSlices carry the label "kubernetes.io/service-name" to identify their parent Service.
        let endpointsByService = buildEndpointMap(endpointSlices: endpointSlices)

        var lines: [String] = []

        // Sort for deterministic output order.
        let sortedServices = services.values.sorted {
            let key0 = "\($0.metadata?.namespace ?? "").\($0.metadata?.name ?? "")"
            let key1 = "\($1.metadata?.namespace ?? "").\($1.metadata?.name ?? "")"
            return key0 < key1
        }

        for svc in sortedServices {
            guard
                let ns = svc.metadata?.namespace,
                let name = svc.metadata?.name,
                let spec = svc.spec
            else { continue }

            let clusterIP = spec.clusterIP ?? ""
            let fqdn = "\(name).\(ns).svc.\(clusterDomain)"

            if clusterIP == "None" {
                // Headless service: emit one A record per ready endpoint IP.
                // For StatefulSet pods, also emit per-pod hostname entries.
                let key = "\(ns)/\(name)"
                if let endpoints = endpointsByService[key] {
                    // Sort by IP for deterministic output.
                    let sorted = endpoints.sorted { $0.ip < $1.ip }
                    for ep in sorted {
                        lines.append("\(ep.ip) \(fqdn)")
                        if let host = ep.hostname, !host.isEmpty {
                            lines.append("\(ep.ip) \(host).\(name).\(ns).svc.\(clusterDomain)")
                        }
                    }
                }
            } else if !clusterIP.isEmpty {
                // type=ExternalName has no ClusterIP and is filtered out by the clusterIP check above.
                // Any clusterIP that is neither empty nor "None" belongs to ClusterIP / NodePort / LoadBalancer.
                lines.append("\(clusterIP) \(fqdn)")
            }
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Private helpers

    /// Builds a map of "namespace/serviceName" → list of ready endpoint (ip, hostname) tuples.
    private func buildEndpointMap(endpointSlices: [String: RawEndpointSlice]) -> [String: [(ip: String, hostname: String?)]] {
        var result: [String: [(ip: String, hostname: String?)]] = [:]
        for (_, slice) in endpointSlices {
            // Only handle IPv4 addresses.
            guard slice.addressType == "IPv4" else { continue }
            guard
                let ns = slice.metadata.namespace,
                let svcName = slice.metadata.labels?["kubernetes.io/service-name"]
            else { continue }

            let key = "\(ns)/\(svcName)"

            for endpoint in slice.endpoints {
                // Only include ready endpoints. The ready condition defaults to true when absent (K8s spec).
                let ready = endpoint.conditions?.ready ?? true
                guard ready else { continue }
                for addr in endpoint.addresses {
                    result[key, default: []].append((ip: addr, hostname: endpoint.hostname))
                }
            }
        }
        return result
    }

    private func countRecords(_ zoneData: String) -> Int {
        zoneData.isEmpty ? 0 : zoneData.components(separatedBy: "\n").filter { !$0.isEmpty }.count
    }
}
