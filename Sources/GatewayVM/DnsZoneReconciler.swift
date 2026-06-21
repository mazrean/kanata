import Foundation
import Logging
import SwiftkubeModel

// MARK: - DnsZoneReconciler

/// Actor that generates CoreDNS zone data from the Service cache and pushes it to GatewayControl.
///
/// Records generated:
/// - `<svc>.<ns>.svc.cluster.local` → ClusterIP (FQDN only)
///
/// Short names (e.g. `<svc>.<ns>`) are not emitted on the CoreDNS side because the Pod's
/// resolv.conf `search` domains expand them on the client side.
///
/// kube-dns (10.96.0.10) is included as an ordinary ClusterIP Service, so no special handling
/// is needed; it is generated automatically when present in the Service cache.
///
/// Out of scope (deferred): SRV records / headless services / PTR records / ExternalName.
///
/// Output format: /etc/hosts-compatible format read by the CoreDNS `hosts` plugin (full replace, idempotent).
/// The CoreDNS Corefile side accepts it with: `hosts /etc/coredns/cluster.hosts { ttl 30; reload 5s; fallthrough }`.
/// ```
/// 10.96.1.1 my-svc.default.svc.cluster.local
/// 10.96.1.2 other-svc.kube-system.svc.cluster.local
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

    /// Receives a Service snapshot, computes DNS zone data, and pushes it.
    ///
    /// Uses atomic full-replace: receives the full set every time and recomputes the entire content.
    /// Calls applyDNSZone with the regenerated data regardless of whether a Service was added, modified, or deleted.
    public func reconcile(services: [String: core.v1.Service]) async {
        let zoneData = buildZoneData(services: services)
        do {
            try await gatewayControl.applyDNSZone(zoneData)
            logger.info("DnsZoneReconciler: DNS zone applied",
                        metadata: ["records": .stringConvertible(countRecords(zoneData))])
        } catch {
            logger.error("DnsZoneReconciler: failed to apply DNS zone",
                         metadata: ["error": .string("\(error)")])
        }
    }

    // MARK: - Zone data generation

    /// Generates CoreDNS hosts-format zone data from a Service snapshot.
    ///
    /// - Parameter services: Cache snapshot of UID → Service
    /// - Returns: /etc/hosts-compatible string suitable for the CoreDNS `hosts` plugin
    public func buildZoneData(services: [String: core.v1.Service]) -> String {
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
                let spec = svc.spec,
                let clusterIP = spec.clusterIP,
                !clusterIP.isEmpty,
                clusterIP != "None"         // exclude headless services
            else { continue }

            // type=ExternalName has no ClusterIP and is filtered out by the clusterIP check above.
            // Any clusterIP that is neither empty nor "None" belongs to ClusterIP / NodePort / LoadBalancer.

            let fqdn = "\(name).\(ns).svc.\(clusterDomain)"
            lines.append("\(clusterIP) \(fqdn)")
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Private helpers

    private func countRecords(_ zoneData: String) -> Int {
        zoneData.isEmpty ? 0 : zoneData.components(separatedBy: "\n").filter { !$0.isEmpty }.count
    }
}
