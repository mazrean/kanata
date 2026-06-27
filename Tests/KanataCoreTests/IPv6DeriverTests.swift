import Foundation
import Testing

@testable import KanataCore

// MARK: - podIPv6

@Suite("IPv6Deriver.podIPv6")
struct PodIPv6Tests {

    private let prefix = "fd00:0:0:d2::/64"

    // MARK: Normal cases — specific octet values

    @Test("last octet .1 → ::1")
    func octet1() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210.1", prefix: prefix) == "fd00:0:0:d2::1")
    }

    @Test("last octet .4 → ::4")
    func octet4() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210.4", prefix: prefix) == "fd00:0:0:d2::4")
    }

    @Test("last octet .5 → ::5")
    func octet5() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210.5", prefix: prefix) == "fd00:0:0:d2::5")
    }

    @Test("last octet .8 → ::8")
    func octet8() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210.8", prefix: prefix) == "fd00:0:0:d2::8")
    }

    @Test("last octet .10 → ::a (hex conversion)")
    func octet10() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210.10", prefix: prefix) == "fd00:0:0:d2::a")
    }

    @Test("last octet .200 → ::c8 (hex conversion)")
    func octet200() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210.200", prefix: prefix) == "fd00:0:0:d2::c8")
    }

    @Test("last octet .254 → ::fe (hex conversion)")
    func octet254() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210.254", prefix: prefix) == "fd00:0:0:d2::fe")
    }

    @Test("last octet .255 → ::ff (max value)")
    func octet255() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210.255", prefix: prefix) == "fd00:0:0:d2::ff")
    }

    @Test("last octet .0 → ::0 (network address)")
    func octet0() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210.0", prefix: prefix) == "fd00:0:0:d2::0")
    }

    // MARK: Different prefixes

    @Test("prefix fd00:0:0:1:: works correctly")
    func differentPrefix() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.1.100", prefix: "fd00:0:0:1::/64") == "fd00:0:0:1::64")
    }

    @Test("prefix with longer network part")
    func longerPrefix() {
        #expect(IPv6Deriver.podIPv6(ipv4: "10.0.0.16", prefix: "fd12:3456:789a:abcd::/64") == "fd12:3456:789a:abcd::10")
    }

    // MARK: nil / invalid prefix cases

    @Test("nil prefix → nil")
    func nilPrefix() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210.8", prefix: nil) == nil)
    }

    @Test("empty prefix string → nil")
    func emptyPrefix() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210.8", prefix: "") == nil)
    }

    @Test("prefix with no '::' separator → nil")
    func prefixNoDoublColon() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210.8", prefix: "fd00:0:0:d2/64") == nil)
    }

    @Test("prefix with empty network part (just '::') → nil")
    func prefixEmptyNetworkPart() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210.8", prefix: "::/64") == nil)
    }

    @Test("prefix with single group before '::' (no colon in network part) → nil")
    func prefixSingleGroupBeforeDoubleColon() {
        // "fd00::" has network part "fd00" which has no ":" → rejected
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210.8", prefix: "fd00::/64") == nil)
    }

    // MARK: Invalid IPv4 cases

    @Test("malformed IPv4 (too few octets) → nil")
    func ipv4TooFewOctets() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210", prefix: prefix) == nil)
    }

    @Test("malformed IPv4 (too many octets) → nil")
    func ipv4TooManyOctets() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210.8.1", prefix: prefix) == nil)
    }

    @Test("malformed IPv4 (non-numeric octet) → nil")
    func ipv4NonNumericOctet() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210.x", prefix: prefix) == nil)
    }

    @Test("empty IPv4 string → nil")
    func ipv4Empty() {
        #expect(IPv6Deriver.podIPv6(ipv4: "", prefix: prefix) == nil)
    }

    @Test("last octet out of UInt8 range (256) → nil")
    func ipv4LastOctetOutOfRange() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210.256", prefix: prefix) == nil)
    }

    @Test("negative last octet → nil")
    func ipv4NegativeLastOctet() {
        #expect(IPv6Deriver.podIPv6(ipv4: "192.168.210.-1", prefix: prefix) == nil)
    }
}

// MARK: - gatewayIPv6

@Suite("IPv6Deriver.gatewayIPv6")
struct GatewayIPv6Tests {

    // MARK: Normal cases

    @Test("standard ULA prefix → gateway")
    func standardPrefix() {
        #expect(IPv6Deriver.gatewayIPv6(prefix: "fd00:0:0:d2::/64") == "fd00:0:0:d2::1")
    }

    @Test("prefix fd00:0:0:1:: → gateway ::1")
    func prefixOne() {
        #expect(IPv6Deriver.gatewayIPv6(prefix: "fd00:0:0:1::/64") == "fd00:0:0:1::1")
    }

    @Test("prefix with longer network part")
    func longerPrefix() {
        #expect(IPv6Deriver.gatewayIPv6(prefix: "fd12:3456:789a:abcd::/64") == "fd12:3456:789a:abcd::1")
    }

    @Test("prefix without length suffix still works")
    func prefixNoLenSuffix() {
        #expect(IPv6Deriver.gatewayIPv6(prefix: "fd00:0:0:d2::") == "fd00:0:0:d2::1")
    }

    // MARK: nil / invalid cases

    @Test("nil prefix → nil")
    func nilPrefix() {
        #expect(IPv6Deriver.gatewayIPv6(prefix: nil) == nil)
    }

    @Test("empty prefix string → nil")
    func emptyPrefix() {
        #expect(IPv6Deriver.gatewayIPv6(prefix: "") == nil)
    }

    @Test("prefix with no '::' separator → nil")
    func prefixNoDoubleColon() {
        #expect(IPv6Deriver.gatewayIPv6(prefix: "fd00:0:0:d2/64") == nil)
    }

    @Test("prefix with empty network part ('::') → nil")
    func prefixEmptyNetworkPart() {
        #expect(IPv6Deriver.gatewayIPv6(prefix: "::/64") == nil)
    }

    @Test("prefix with single group (no colon in network part) → nil")
    func prefixSingleGroup() {
        #expect(IPv6Deriver.gatewayIPv6(prefix: "fd00::/64") == nil)
    }
}
