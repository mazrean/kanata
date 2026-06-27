import Foundation
import SwiftkubeModel  // IntOrString dependency remains on SwiftkubeModel

// MARK: - EndpointPortResolver
//
// Pure (logger-free) resolution of a Service port's targetPort to the concrete
// container port, using the backing EndpointSlice port list.
//
// Background:
//   A Service port may declare `targetPort` as a NAME (e.g. "http") rather than a number.
//   The real container port is whichever container declares that name, which
//   kube-controller-manager resolves and writes into EndpointSlice.ports[].port,
//   keyed by the Service port's `name`.
//
//   ProxyReconciler.resolveTargetPort performs the same matching for nft rule generation.
//   This standalone helper exists so the identical logic can be shared by HostPortProxy
//   (NodePort host port-forwarding) and exercised directly by tests.

/// Resolves a Service port's targetPort to a concrete container port number.
public enum EndpointPortResolver {

    /// Resolves the concrete container port for a Service port.
    ///
    /// Resolution order (a strict superset of `ProxyReconciler.resolveTargetPort`):
    ///   1. If the Service port has a name, scan the EndpointSlice `ports[]` for an entry whose
    ///      protocol matches AND whose `name` exactly matches, and return its `port`. This exact
    ///      pass runs first so that a mixed multi-port slice (e.g. an unnamed port listed before the
    ///      named one) cannot shadow the intended named port.
    ///   2. Scan again, this time also accepting a wildcard match (both names nil/empty), and return
    ///      its `port` — the authoritative resolution for named targetPort / single unnamed port.
    ///   3. Otherwise, if the Service's `targetPort` is a plain integer, return it.
    ///   4. Otherwise (named targetPort with no matching EndpointSlice port), return nil — the
    ///      port cannot be resolved.
    ///
    /// - Parameters:
    ///   - svcPortName: Service port `name` (`spec.ports[].name`). May be nil.
    ///   - svcTargetPort: Service port `targetPort` (`spec.ports[].targetPort`). May be numeric or named.
    ///   - slices: EndpointSlices already filtered to the target Service.
    ///   - proto: Lowercased protocol to match against (e.g. "tcp").
    /// - Returns: The resolved container port, or nil if it cannot be resolved.
    public static func resolve(
        svcPortName: String?,
        svcTargetPort: IntOrString?,
        slices: [RawEndpointSlice],
        proto: String
    ) -> Int32? {
        // Pass 1: exact name match only. Skipped when the Service port has no name.
        // This guarantees a named Service port resolves to the matching EndpointSlice port
        // even when an unnamed (wildcard) port precedes it in a mixed multi-port slice.
        if let svcName = svcPortName, !svcName.isEmpty {
            for slice in slices {
                guard let slicePorts = slice.ports else { continue }
                for ep in slicePorts {
                    let epProto = (ep.protocol ?? "TCP").lowercased()
                    guard epProto == proto else { continue }
                    guard let epName = ep.name, !epName.isEmpty, epName == svcName else { continue }
                    if let port = ep.port {
                        return port
                    }
                }
            }
        }

        // Pass 2: name match OR wildcard (both names nil/empty). Preserves the single-unnamed-port
        // behavior and the case where the EndpointSlice port carries no name.
        for slice in slices {
            guard let slicePorts = slice.ports else { continue }
            for ep in slicePorts {
                let epProto = (ep.protocol ?? "TCP").lowercased()
                guard epProto == proto else { continue }

                // Accept when names match, or when both are nil/empty.
                let nameMatch: Bool
                if let svcName = svcPortName, let epName = ep.name, !svcName.isEmpty, !epName.isEmpty {
                    nameMatch = svcName == epName
                } else {
                    nameMatch = true
                }

                if nameMatch, let port = ep.port {
                    return port
                }
            }
        }

        // No EndpointSlice port info — fall back to a numeric Service targetPort.
        //    IntOrString is a Codable struct; extract the integer value via JSON round-trip.
        if let targetPort = svcTargetPort,
            let data = try? JSONEncoder().encode(targetPort),
            let intVal = try? JSONDecoder().decode(Int32.self, from: data)
        {
            return intVal
        }

        // Named targetPort with no matching EndpointSlice port: cannot resolve.
        return nil
    }
}
