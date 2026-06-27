import Testing

@testable import PodRuntime

// MARK: - clusterIPRouteArgs

@Suite("clusterIPRouteArgs")
struct ClusterIPRouteArgsTests {

    // Locks the kanata-probe CLI contract: if someone changes the argv, this test breaks (intended).

    @Test("typical service CIDR and gateway IP produce correct argv")
    func testTypicalArgs() {
        let result = clusterIPRouteArgs(serviceCIDR: "10.96.0.0/12", gatewayIP: "192.168.200.5")
        #expect(
            result == [
                "/run/kanata/bin/kanata-probe",
                "route",
                "replace",
                "10.96.0.0/12",
                "via",
                "192.168.200.5",
                "dev",
                "eth0",
            ])
    }

    @Test("alternate CIDR /16 and different gateway IP")
    func testAlternateCIDR16() {
        let result = clusterIPRouteArgs(serviceCIDR: "10.0.0.0/16", gatewayIP: "192.168.100.5")
        #expect(
            result == [
                "/run/kanata/bin/kanata-probe",
                "route",
                "replace",
                "10.0.0.0/16",
                "via",
                "192.168.100.5",
                "dev",
                "eth0",
            ])
    }

    @Test("IPv6 service CIDR and IPv6 gateway IP")
    func testIPv6Args() {
        let result = clusterIPRouteArgs(
            serviceCIDR: "fd00::/108", gatewayIP: "fd12:3456:789a::5")
        #expect(
            result == [
                "/run/kanata/bin/kanata-probe",
                "route",
                "replace",
                "fd00::/108",
                "via",
                "fd12:3456:789a::5",
                "dev",
                "eth0",
            ])
    }

    @Test("probe path is always the first element")
    func testProbePath() {
        let result = clusterIPRouteArgs(serviceCIDR: "172.16.0.0/12", gatewayIP: "10.0.0.1")
        #expect(result.first == "/run/kanata/bin/kanata-probe")
    }

    @Test("argv always has exactly 8 elements")
    func testArgvCount() {
        let result = clusterIPRouteArgs(serviceCIDR: "10.96.0.0/12", gatewayIP: "192.168.200.5")
        #expect(result.count == 8)
    }
}

// MARK: - needsClusterIPRoute

@Suite("needsClusterIPRoute")
struct NeedsClusterIPRouteTests {

    // True only when useHostGateway=true AND !isGatewayPod AND !serviceCIDR.isEmpty

    @Test("returns true when useHostGateway=true, isGatewayPod=false, serviceCIDR non-empty")
    func testTrueCase() {
        #expect(
            needsClusterIPRoute(
                useHostGateway: true,
                isGatewayPod: false,
                serviceCIDR: "10.96.0.0/12"
            )
        )
    }

    @Test("returns false when useHostGateway=false (other args route-eligible)")
    func testFalseWhenUseHostGatewayFalse() {
        #expect(
            !needsClusterIPRoute(
                useHostGateway: false,
                isGatewayPod: false,
                serviceCIDR: "10.96.0.0/12"
            )
        )
    }

    @Test("returns false when isGatewayPod=true (gateway does not route to itself)")
    func testFalseWhenIsGatewayPodTrue() {
        #expect(
            !needsClusterIPRoute(
                useHostGateway: true,
                isGatewayPod: true,
                serviceCIDR: "10.96.0.0/12"
            )
        )
    }

    @Test("returns false when serviceCIDR is empty string")
    func testFalseWhenServiceCIDREmpty() {
        #expect(
            !needsClusterIPRoute(
                useHostGateway: true,
                isGatewayPod: false,
                serviceCIDR: ""
            )
        )
    }

    @Test("returns false when both useHostGateway=false and isGatewayPod=true")
    func testFalseWhenBothFalseFlags() {
        #expect(
            !needsClusterIPRoute(
                useHostGateway: false,
                isGatewayPod: true,
                serviceCIDR: "10.96.0.0/12"
            )
        )
    }

    @Test("returns false when all three negative conditions hold")
    func testFalseWhenAllNegative() {
        #expect(
            !needsClusterIPRoute(
                useHostGateway: false,
                isGatewayPod: true,
                serviceCIDR: ""
            )
        )
    }
}
