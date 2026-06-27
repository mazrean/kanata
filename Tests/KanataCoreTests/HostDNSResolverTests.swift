import Foundation
import Testing

@testable import KanataCore

// MARK: - filterUpstreamDNS

@Suite("filterUpstreamDNS")
struct FilterUpstreamDNSTests {

    // Helpers
    private let clusterDNS = "10.96.0.10"
    private let podSubnet = "10.244.0.0/16"
    private let serviceSubnet = "10.96.0.0/12"

    @Test("loopback 127.0.0.1 is dropped")
    func loopbackIPv4Dropped() {
        let result = filterUpstreamDNS(
            ["127.0.0.1"],
            clusterDNS: clusterDNS,
            podSubnet: podSubnet,
            serviceSubnet: serviceSubnet
        )
        #expect(!result.contains("127.0.0.1"))
        #expect(result == ["1.1.1.1", "8.8.8.8"])
    }

    @Test("loopback 127.0.0.53 is dropped")
    func loopbackSystemdResolved() {
        let result = filterUpstreamDNS(
            ["127.0.0.53"],
            clusterDNS: clusterDNS,
            podSubnet: podSubnet,
            serviceSubnet: serviceSubnet
        )
        #expect(!result.contains("127.0.0.53"))
        #expect(result == ["1.1.1.1", "8.8.8.8"])
    }

    @Test("IPv6 ::1 is dropped")
    func ipv6LoopbackDropped() {
        let result = filterUpstreamDNS(
            ["::1"],
            clusterDNS: clusterDNS,
            podSubnet: podSubnet,
            serviceSubnet: serviceSubnet
        )
        #expect(!result.contains("::1"))
        #expect(result == ["1.1.1.1", "8.8.8.8"])
    }

    @Test("IPv6 fe80::1 link-local is dropped")
    func ipv6LinkLocalDropped() {
        let result = filterUpstreamDNS(
            ["fe80::1"],
            clusterDNS: clusterDNS,
            podSubnet: podSubnet,
            serviceSubnet: serviceSubnet
        )
        #expect(!result.contains("fe80::1"))
        #expect(result == ["1.1.1.1", "8.8.8.8"])
    }

    @Test("IPv6 2001:4860:4860::8888 global unicast is dropped")
    func ipv6GlobalDropped() {
        let result = filterUpstreamDNS(
            ["2001:4860:4860::8888"],
            clusterDNS: clusterDNS,
            podSubnet: podSubnet,
            serviceSubnet: serviceSubnet
        )
        #expect(!result.contains("2001:4860:4860::8888"))
        #expect(result == ["1.1.1.1", "8.8.8.8"])
    }

    @Test("link-local 169.254.x.x is dropped")
    func linkLocalDropped() {
        let result = filterUpstreamDNS(
            ["169.254.169.254"],
            clusterDNS: clusterDNS,
            podSubnet: podSubnet,
            serviceSubnet: serviceSubnet
        )
        #expect(!result.contains("169.254.169.254"))
        #expect(result == ["1.1.1.1", "8.8.8.8"])
    }

    @Test("clusterDNS exact match is dropped")
    func clusterDNSDropped() {
        let result = filterUpstreamDNS(
            ["10.96.0.10"],
            clusterDNS: clusterDNS,
            podSubnet: podSubnet,
            serviceSubnet: serviceSubnet
        )
        #expect(!result.contains("10.96.0.10"))
        #expect(result == ["1.1.1.1", "8.8.8.8"])
    }

    @Test("address inside podSubnet CIDR is dropped")
    func podSubnetDropped() {
        // 10.244.1.5 is inside 10.244.0.0/16
        let result = filterUpstreamDNS(
            ["10.244.1.5"],
            clusterDNS: clusterDNS,
            podSubnet: podSubnet,
            serviceSubnet: serviceSubnet
        )
        #expect(!result.contains("10.244.1.5"))
        #expect(result == ["1.1.1.1", "8.8.8.8"])
    }

    @Test("address inside serviceSubnet CIDR is dropped")
    func serviceSubnetDropped() {
        // serviceSubnet = "10.96.0.0/12" → bit-precise mask compare (range 10.96.0.0 … 10.111.255.255).
        // 10.96.5.5 is inside the network base octets, so it is dropped.
        let result = filterUpstreamDNS(
            ["10.96.5.5"],
            clusterDNS: clusterDNS,
            podSubnet: podSubnet,
            serviceSubnet: serviceSubnet
        )
        #expect(!result.contains("10.96.5.5"))
        #expect(result == ["1.1.1.1", "8.8.8.8"])
    }

    @Test("/12 CIDR: non-octet-aligned 10.97.x.x is dropped (bit-precise mask)")
    func cidr12NonAligned97Dropped() {
        // 10.97.5.5 is inside 10.96.0.0/12 (10.96.0.0 … 10.111.255.255).
        // The old octet-rounded compare missed this; bit-precise masking catches it.
        let result = filterUpstreamDNS(
            ["10.97.5.5"],
            clusterDNS: "10.96.0.10",
            podSubnet: nil,
            serviceSubnet: "10.96.0.0/12"
        )
        #expect(!result.contains("10.97.5.5"))
        #expect(result == ["1.1.1.1", "8.8.8.8"])
    }

    @Test("/12 CIDR: upper-boundary 10.111.0.1 is dropped")
    func cidr12UpperBoundaryDropped() {
        // 10.111.0.1 is the top of the 10.96.0.0/12 range.
        let result = filterUpstreamDNS(
            ["10.111.0.1"],
            clusterDNS: "10.96.0.10",
            podSubnet: nil,
            serviceSubnet: "10.96.0.0/12"
        )
        #expect(!result.contains("10.111.0.1"))
        #expect(result == ["1.1.1.1", "8.8.8.8"])
    }

    @Test("/12 CIDR: just-outside 10.112.0.1 is KEPT")
    func cidr12JustOutsideKept() {
        // 10.112.0.1 is one network above 10.96.0.0/12 → must NOT be dropped.
        let result = filterUpstreamDNS(
            ["10.112.0.1"],
            clusterDNS: "10.96.0.10",
            podSubnet: nil,
            serviceSubnet: "10.96.0.0/12"
        )
        #expect(result.contains("10.112.0.1"))
        // Kept entry appears before the appended public fallbacks.
        #expect(result == ["10.112.0.1", "1.1.1.1", "8.8.8.8"])
    }

    @Test("public fallback always appended even when no input")
    func emptyInputFallback() {
        let result = filterUpstreamDNS(
            [],
            clusterDNS: clusterDNS,
            podSubnet: nil,
            serviceSubnet: nil
        )
        #expect(result == ["1.1.1.1", "8.8.8.8"])
    }

    @Test("public fallback not duplicated when already in discovered list")
    func fallbackDeduped() {
        let result = filterUpstreamDNS(
            ["1.1.1.1"],
            clusterDNS: clusterDNS,
            podSubnet: nil,
            serviceSubnet: nil
        )
        // 1.1.1.1 must appear exactly once
        #expect(result.filter { $0 == "1.1.1.1" }.count == 1)
        #expect(result.contains("8.8.8.8"))
    }

    @Test("normal private resolver is kept before fallbacks")
    func normalResolverKept() {
        let result = filterUpstreamDNS(
            ["192.168.1.1"],
            clusterDNS: clusterDNS,
            podSubnet: podSubnet,
            serviceSubnet: serviceSubnet
        )
        #expect(result.contains("192.168.1.1"))
        // Must appear before public fallbacks
        let idx192 = result.firstIndex(of: "192.168.1.1")!
        let idx111 = result.firstIndex(of: "1.1.1.1")!
        #expect(idx192 < idx111)
        #expect(result.last == "8.8.8.8")
    }

    @Test("order of kept entries is preserved")
    func orderPreserved() {
        let result = filterUpstreamDNS(
            ["192.168.1.1", "192.168.1.2"],
            clusterDNS: clusterDNS,
            podSubnet: podSubnet,
            serviceSubnet: serviceSubnet
        )
        let idx1 = result.firstIndex(of: "192.168.1.1")!
        let idx2 = result.firstIndex(of: "192.168.1.2")!
        #expect(idx1 < idx2)
    }

    @Test("duplicate entries in discovered list are deduped")
    func duplicatesDeduped() {
        let result = filterUpstreamDNS(
            ["192.168.1.1", "192.168.1.1", "192.168.1.1"],
            clusterDNS: clusterDNS,
            podSubnet: podSubnet,
            serviceSubnet: serviceSubnet
        )
        #expect(result.filter { $0 == "192.168.1.1" }.count == 1)
    }

    @Test("mixed valid and invalid entries — only valid ones kept")
    func mixedEntries() {
        let result = filterUpstreamDNS(
            ["127.0.0.1", "192.168.1.1", "::1", "10.96.0.10", "8.8.4.4"],
            clusterDNS: clusterDNS,
            podSubnet: podSubnet,
            serviceSubnet: serviceSubnet
        )
        #expect(!result.contains("127.0.0.1"))
        #expect(!result.contains("::1"))
        #expect(!result.contains("10.96.0.10"))
        #expect(result.contains("192.168.1.1"))
        #expect(result.contains("8.8.4.4"))
        // Public fallbacks still appended
        #expect(result.contains("1.1.1.1"))
        #expect(result.contains("8.8.8.8"))
    }

    @Test("nil subnets — no subnet filtering applied")
    func nilSubnets() {
        // An address that would be inside a subnet if subnets were provided
        let result = filterUpstreamDNS(
            ["10.244.1.5", "10.96.0.1"],
            clusterDNS: "10.96.0.10",
            podSubnet: nil,
            serviceSubnet: nil
        )
        // Without subnets, these should pass through (except clusterDNS exact)
        #expect(result.contains("10.244.1.5"))
        #expect(result.contains("10.96.0.1"))
    }

    @Test("bare prefix subnet format is respected")
    func barePrefixSubnet() {
        // Use bare prefix "10.244" — anything starting with 10.244 should be dropped
        let result = filterUpstreamDNS(
            ["10.244.5.5"],
            clusterDNS: clusterDNS,
            podSubnet: "10.244",
            serviceSubnet: nil
        )
        #expect(!result.contains("10.244.5.5"))
        #expect(result == ["1.1.1.1", "8.8.8.8"])
    }

    @Test("empty and whitespace-only entries are dropped")
    func emptyAndWhitespaceEntriesDropped() {
        let result = filterUpstreamDNS(
            ["", "  ", "192.168.1.1"],
            clusterDNS: clusterDNS,
            podSubnet: podSubnet,
            serviceSubnet: serviceSubnet
        )
        // No empty/whitespace element survives.
        #expect(!result.contains(""))
        #expect(!result.contains("  "))
        #expect(!result.contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }))
        // The real resolver is kept, fallbacks appended at the end.
        #expect(result == ["192.168.1.1", "1.1.1.1", "8.8.8.8"])
    }
}

// MARK: - parseScutilDNSOutput

@Suite("parseScutilDNSOutput")
struct ParseScutilDNSOutputTests {

    @Test("typical scutil --dns output extracts addresses")
    func typicalOutput() {
        let sample = """
            DNS configuration

            resolver #1
              search domain[0] : local
              nameserver[0] : 8.8.8.8
              nameserver[1] : 8.8.4.4
              if_index : 5 (en0)
              flags    : Request A records
              reach    : 0x00000002 (Reachable)

            resolver #2
              nameserver[0] : 192.168.1.1
              if_index : 6 (en1)
            """
        let result = parseScutilDNSOutput(sample)
        #expect(result.contains("8.8.8.8"))
        #expect(result.contains("8.8.4.4"))
        #expect(result.contains("192.168.1.1"))
    }

    @Test("duplicates in scutil output are deduped")
    func scutilDuplicatesDeduped() {
        let sample = """
              nameserver[0] : 8.8.8.8
              nameserver[1] : 8.8.8.8
            """
        let result = parseScutilDNSOutput(sample)
        #expect(result.filter { $0 == "8.8.8.8" }.count == 1)
    }

    @Test("empty string yields empty result")
    func emptyString() {
        let result = parseScutilDNSOutput("")
        #expect(result.isEmpty)
    }

    @Test("lines without nameserver prefix are ignored")
    func irrelevantLinesIgnored() {
        let sample = """
            DNS configuration
              search domain[0] : example.com
              flags : 0x00000000
            """
        let result = parseScutilDNSOutput(sample)
        #expect(result.isEmpty)
    }

    @Test("order of addresses matches order of appearance")
    func orderMatches() {
        let sample = """
              nameserver[0] : 1.2.3.4
              nameserver[1] : 5.6.7.8
            """
        let result = parseScutilDNSOutput(sample)
        #expect(result == ["1.2.3.4", "5.6.7.8"])
    }
}

// MARK: - buildCoreDNSCorefile

@Suite("buildCoreDNSCorefile")
struct BuildCoreDNSCorefileTests {

    @Test("contains cluster.local in-addr.arpa ip6.arpa server block")
    func clusterLocalBlock() {
        let corefile = buildCoreDNSCorefile(upstreams: ["1.1.1.1", "8.8.8.8"])
        #expect(corefile.contains("cluster.local in-addr.arpa ip6.arpa {"))
    }

    @Test("contains catch-all dot block")
    func dotBlock() {
        let corefile = buildCoreDNSCorefile(upstreams: ["1.1.1.1", "8.8.8.8"])
        #expect(corefile.contains(". {"))
    }

    @Test("forward directive contains all upstreams space-joined")
    func forwardDirective() {
        let corefile = buildCoreDNSCorefile(upstreams: ["1.1.1.1", "8.8.8.8"])
        #expect(corefile.contains("forward . 1.1.1.1 8.8.8.8"))
    }

    @Test("forward directive with three upstreams space-joined")
    func forwardDirectiveThreeUpstreams() {
        let corefile = buildCoreDNSCorefile(upstreams: ["192.168.1.1", "1.1.1.1", "8.8.8.8"])
        #expect(corefile.contains("forward . 192.168.1.1 1.1.1.1 8.8.8.8"))
    }

    @Test("policy sequential is present")
    func policySequential() {
        let corefile = buildCoreDNSCorefile(upstreams: ["1.1.1.1", "8.8.8.8"])
        #expect(corefile.contains("policy sequential"))
    }

    @Test("max_concurrent 1000 is present")
    func maxConcurrent() {
        let corefile = buildCoreDNSCorefile(upstreams: ["1.1.1.1", "8.8.8.8"])
        #expect(corefile.contains("max_concurrent 1000"))
    }

    @Test("loop plugin is NOT present")
    func loopAbsent() {
        let corefile = buildCoreDNSCorefile(upstreams: ["1.1.1.1", "8.8.8.8"])
        // Must not contain a standalone "loop" directive line
        let lines = corefile.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(!lines.contains("loop"))
    }

    @Test("hosts /etc/coredns/cluster.hosts is present")
    func hostsDirective() {
        let corefile = buildCoreDNSCorefile(upstreams: ["1.1.1.1", "8.8.8.8"])
        #expect(corefile.contains("hosts /etc/coredns/cluster.hosts"))
    }

    @Test("hosts block does NOT contain fallthrough")
    func hostsFallthrough() {
        let corefile = buildCoreDNSCorefile(upstreams: ["1.1.1.1", "8.8.8.8"])
        // fallthrough is intentionally omitted: musl libc treats SERVFAIL from a fallthrough
        // lookup as fatal and stops search domain traversal, breaking external DNS for Alpine/distroless pods.
        #expect(!corefile.contains("fallthrough"))
    }

    @Test("single upstream works")
    func singleUpstream() {
        let corefile = buildCoreDNSCorefile(upstreams: ["1.1.1.1"])
        // The forward line starts with "forward . 1.1.1.1"
        #expect(corefile.contains("forward . 1.1.1.1"))
        // The single upstream is space-joined correctly (joined returns the address as-is)
        let lines = corefile.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(lines.contains(where: { $0.hasPrefix("forward . 1.1.1.1") }))
    }
}
