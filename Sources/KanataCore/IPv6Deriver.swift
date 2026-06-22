// IPv6Deriver — pure functions for deriving Pod IPv6 addresses from ULA prefix + IPv4 address.
//
// Design: stateless, no side-effects. All functions return nil on invalid/nil input so that
// callers running in IPv4-only environments can safely ignore IPv6 derivation without throwing.

import Foundation

/// Pure functions for deriving IPv6 addresses from a ULA /64 prefix and an IPv4 address.
///
/// All functions are nil-safe: invalid or nil input always produces nil output.
/// No exceptions are thrown.
public enum IPv6Deriver {

    /// Derives a Pod IPv6 address from an IPv4 address and a ULA /64 prefix.
    ///
    /// The host identifier is the lowest octet of the IPv4 address, expressed in hexadecimal.
    /// The network part of the prefix is extracted (everything before "::") and the host ID
    /// is appended as "::HH" where HH is the hex value of the last IPv4 octet.
    ///
    /// Examples:
    /// - `podIPv6(ipv4: "192.168.210.8",  prefix: "fd00:0:0:d2::/64")` → `"fd00:0:0:d2::8"`
    /// - `podIPv6(ipv4: "192.168.210.10", prefix: "fd00:0:0:d2::/64")` → `"fd00:0:0:d2::a"`
    /// - `podIPv6(ipv4: "192.168.210.200",prefix: "fd00:0:0:d2::/64")` → `"fd00:0:0:d2::c8"`
    /// - `podIPv6(ipv4: "192.168.210.254",prefix: "fd00:0:0:d2::/64")` → `"fd00:0:0:d2::fe"`
    ///
    /// - Parameters:
    ///   - ipv4: Dotted-decimal IPv4 address string (e.g. "192.168.210.8").
    ///   - prefix: ULA /64 prefix string (e.g. "fd00:0:0:d2::/64"). nil → returns nil.
    /// - Returns: Derived IPv6 address string, or nil if either input is invalid.
    public static func podIPv6(ipv4: String, prefix: String?) -> String? {
        guard let prefix else { return nil }
        guard let networkPart = extractNetworkPart(prefix) else { return nil }
        guard let lastOctet = extractLastOctet(ipv4) else { return nil }
        return "\(networkPart)::\(String(lastOctet, radix: 16))"
    }

    /// Returns the gateway IPv6 address of a /64 ULA prefix (the ::1 address).
    ///
    /// Examples:
    /// - `gatewayIPv6(prefix: "fd00:0:0:d2::/64")` → `"fd00:0:0:d2::1"`
    /// - `gatewayIPv6(prefix: nil)`                  → `nil`
    ///
    /// - Parameter prefix: ULA /64 prefix string (e.g. "fd00:0:0:d2::/64"). nil → returns nil.
    /// - Returns: Gateway address string, or nil if prefix is nil or invalid.
    public static func gatewayIPv6(prefix: String?) -> String? {
        guard let prefix else { return nil }
        guard let networkPart = extractNetworkPart(prefix) else { return nil }
        return "\(networkPart)::1"
    }
}

// MARK: - Private helpers

extension IPv6Deriver {

    /// Extracts the network part of a /64 prefix string.
    ///
    /// Input: "fd00:0:0:d2::/64"  → Output: "fd00:0:0:d2"
    /// Input: "fd00:0:0:d2::"     → Output: "fd00:0:0:d2"   (no /len, ends with ::)
    /// Input: ""                  → nil
    /// Input: "::"                → nil  (empty network part)
    private static func extractNetworkPart(_ prefix: String) -> String? {
        // Strip the prefix length suffix (e.g. "/64").
        let withoutLen = prefix.components(separatedBy: "/").first ?? prefix
        guard !withoutLen.isEmpty else { return nil }

        // A compressed /64 ULA must contain the "::" zero-run marker. Reject inputs
        // lacking it (e.g. "fd00:0:0:d2/64") as malformed — we only handle the canonical
        // "xxxx:xxxx:xxxx:xxxx::" form.
        guard withoutLen.contains("::") else { return nil }

        // The network part ends at "::"; split on it and take the first component.
        let parts = withoutLen.components(separatedBy: "::")
        guard let networkSection = parts.first, !networkSection.isEmpty else { return nil }

        // Sanity: must contain at least one ":" (e.g. "fd00:0:0:d2") to be a valid prefix.
        guard networkSection.contains(":") else { return nil }

        return networkSection
    }

    /// Extracts the last octet of a dotted-decimal IPv4 address as a UInt8.
    ///
    /// Input: "192.168.210.8" → 8
    /// Input: "10.0.0.254"   → 254
    /// Input: ""             → nil
    private static func extractLastOctet(_ ipv4: String) -> UInt8? {
        let octets = ipv4.components(separatedBy: ".")
        guard octets.count == 4, let last = UInt8(octets[3]) else { return nil }
        return last
    }
}
