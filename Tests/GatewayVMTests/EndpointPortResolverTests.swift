// EndpointPortResolverTests — Unit tests for EndpointPortResolver.
//
// EndpointPortResolver is the shared, logger-free targetPort resolver used by HostPortProxy
// (NodePort host port-forwarding) to turn a Service port's targetPort — numeric OR a name such
// as "http" — into the concrete container port. Named ports are resolved against the Service's
// EndpointSlice ports[] (matched by Service port name), exactly as kube-controller-manager writes
// the resolved integer there.

import Foundation
import GatewayVM
import SwiftkubeModel
import Testing

@Suite("EndpointPortResolver")
struct EndpointPortResolverTests {

    /// Builds an EndpointSlice carrying the given (name, port, proto) port entries.
    private func makeSlice(
        ports: [(name: String?, port: Int32, proto: String)]
    ) -> RawEndpointSlice {
        RawEndpointSlice(
            metadata: RawEndpointSliceMeta(namespace: "default"),
            addressType: "IPv4",
            endpoints: [],
            ports: ports.map { RawEndpointPort(name: $0.name, port: $0.port, protocol: $0.proto) }
        )
    }

    @Test("numeric targetPort resolves to that integer (EndpointSlice not consulted)")
    func numericTargetPort() {
        // No slices at all: a numeric targetPort must still resolve directly.
        let resolved = EndpointPortResolver.resolve(
            svcPortName: "http",
            svcTargetPort: 8080,
            slices: [],
            proto: "tcp"
        )
        #expect(resolved == 8080)
    }

    @Test("numeric targetPort wins over EndpointSlice only when slice has no matching port")
    func numericTargetPortFallback() {
        // Slice present but for a different protocol → must fall back to the numeric targetPort.
        let slice = makeSlice(ports: [(name: "http", port: 9999, proto: "UDP")])
        let resolved = EndpointPortResolver.resolve(
            svcPortName: "http",
            svcTargetPort: 8080,
            slices: [slice],
            proto: "tcp"
        )
        #expect(resolved == 8080)
    }

    @Test("named targetPort resolves via EndpointSlice when container port differs from svc port")
    func namedTargetPortResolvesViaEndpointSlice() {
        // Service port-facing number is 80; the named "http" container port is 8080.
        // The EndpointSlice carries the controller-resolved port (8080) keyed by the svc port name.
        let slice = makeSlice(ports: [(name: "http", port: 8080, proto: "TCP")])
        let resolved = EndpointPortResolver.resolve(
            svcPortName: "http",
            svcTargetPort: "http",
            slices: [slice],
            proto: "tcp"
        )
        #expect(resolved == 8080)
    }

    @Test("named targetPort matches the correctly-named EndpointSlice port among several")
    func namedTargetPortMatchesByName() {
        let slice = makeSlice(ports: [
            (name: "metrics", port: 9090, proto: "TCP"),
            (name: "http", port: 8080, proto: "TCP"),
        ])
        let resolved = EndpointPortResolver.resolve(
            svcPortName: "http",
            svcTargetPort: "http",
            slices: [slice],
            proto: "tcp"
        )
        #expect(resolved == 8080)
    }

    @Test("named targetPort: unnamed port listed first does not shadow the named port (two-pass)")
    func namedTargetPortNotShadowedByLeadingUnnamedPort() {
        // Mixed multi-port slice: an unnamed (wildcard) port precedes the named "http" port,
        // both TCP. Pass 1's exact-name match must still resolve "http" to 8080, not the
        // earlier unnamed 9999.
        let slice = makeSlice(ports: [
            (name: nil, port: 9999, proto: "TCP"),
            (name: "http", port: 8080, proto: "TCP"),
        ])
        let resolved = EndpointPortResolver.resolve(
            svcPortName: "http",
            svcTargetPort: "http",
            slices: [slice],
            proto: "tcp"
        )
        #expect(resolved == 8080)
    }

    @Test("named targetPort with no matching EndpointSlice port → nil (genuine fallback case)")
    func namedTargetPortUnresolved() {
        // A named targetPort but the slice has not propagated (no ports). Cannot resolve → nil.
        // HostPortProxy treats nil as the genuine fallback to the Service-facing port.
        let slice = makeSlice(ports: [])
        let resolved = EndpointPortResolver.resolve(
            svcPortName: "http",
            svcTargetPort: "http",
            slices: [slice],
            proto: "tcp"
        )
        #expect(resolved == nil)
    }

    @Test("named targetPort with no slices at all → nil")
    func namedTargetPortNoSlices() {
        let resolved = EndpointPortResolver.resolve(
            svcPortName: "http",
            svcTargetPort: "http",
            slices: [],
            proto: "tcp"
        )
        #expect(resolved == nil)
    }

    @Test("nil names on both sides match (single unnamed port)")
    func unnamedPortMatches() {
        let slice = makeSlice(ports: [(name: nil, port: 8080, proto: "TCP")])
        let resolved = EndpointPortResolver.resolve(
            svcPortName: nil,
            svcTargetPort: "http",
            slices: [slice],
            proto: "tcp"
        )
        #expect(resolved == 8080)
    }
}
