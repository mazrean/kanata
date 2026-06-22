import Foundation
import Logging
import SystemConfiguration

// MARK: - Discovery

/// Queries the macOS host for its upstream DNS resolver addresses.
///
/// Primary path: `SCDynamicStore` — reflects the live config (router/ISP/VPN).
/// Fallback path: `scutil --dns` output parsing — used when SCDynamicStore
/// returns an empty list.
///
/// Returns the RAW discovered list, without any filtering.
public func discoverHostDNSResolvers() -> [String] {
    let discovered = discoverViaSCDynamicStore()
    if !discovered.isEmpty {
        return discovered
    }
    return discoverViaScutil()
}

// MARK: - Private: SCDynamicStore path

private func discoverViaSCDynamicStore() -> [String] {
    guard
        let store = SCDynamicStoreCreate(nil, "kanata.dns-discovery" as CFString, nil, nil),
        let rawValue = SCDynamicStoreCopyValue(store, "State:/Network/Global/DNS" as CFString),
        let dict = rawValue as? [String: Any],
        let addresses = dict["ServerAddresses"] as? [String]
    else {
        return []
    }
    return addresses
}

// MARK: - Private: scutil fallback path

/// Runs `/usr/sbin/scutil --dns` and parses `nameserver[N] : X.X.X.X` lines.
/// Follows the house `Process`+`Pipe` pattern from `ClusterManager/LaunchdJobStatus.swift`.
///
/// A 2s timeout guards the cluster-start critical path (`prepareCoreDNSConfigDir`):
/// if `configd` hangs, `scutil` would otherwise block forever. We wait on the process
/// via `terminationHandler` + a semaphore (NOT `readDataToEndOfFile`, which can block
/// unboundedly on a wedged child) and `terminate()` on timeout, returning `[]`.
private func discoverViaScutil() -> [String] {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil")
    proc.arguments = ["--dns"]

    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice

    let done = DispatchSemaphore(value: 0)
    proc.terminationHandler = { _ in done.signal() }

    do {
        try proc.run()
    } catch {
        return []
    }

    // Wait for exit with a bounded timeout. On timeout, kill the child and bail.
    if done.wait(timeout: .now() + 2.0) == .timedOut {
        proc.terminate()
        return []
    }

    guard proc.terminationStatus == 0 else { return [] }

    // Safe to read now: the process has already exited (terminationHandler fired).
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    let output = String(data: data, encoding: .utf8) ?? ""
    return parseScutilDNSOutput(output)
}

/// Parses lines of the form `  nameserver[0] : 192.168.1.1` from `scutil --dns`.
func parseScutilDNSOutput(_ output: String) -> [String] {
    var results: [String] = []
    var seen = Set<String>()
    for line in output.components(separatedBy: "\n") {
        // Match "  nameserver[N] : X.X.X.X"
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("nameserver[") else { continue }
        // After "nameserver[N] : " extract the address
        guard let colonRange = trimmed.range(of: ": ") else { continue }
        let address = String(trimmed[colonRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !address.isEmpty, !seen.contains(address) else { continue }
        seen.insert(address)
        results.append(address)
    }
    return results
}

// MARK: - Filtering (pure)

/// Filters and orders a raw list of DNS resolver addresses for use as CoreDNS upstreams.
///
/// Rules (applied in order):
/// 1. Drop IPv6 upstream addresses.  AAAA records are returned by IPv4 upstreams
///    (DNS query type is transport-independent), so IPv6 upstreams add no value for
///    external AAAA resolution.  Adding them would require IPv6-specific loop-prevention
///    filters (loopback ::1, link-local fe80::/10, ULA pod/service subnets) that are
///    not yet implemented; keeping IPv4-only is the safe minimum.
/// 2. Drop loopback (127.0.0.0/8).
/// 3. Drop link-local (169.254.0.0/16).
/// 4. Drop the cluster DNS IP exactly.
/// 5. Drop any address inside podSubnet or serviceSubnet (loop prevention).
/// 6. Deduplicate, preserving first-seen order.
/// 7. Always append public fallbacks ["1.1.1.1", "8.8.8.8"] at the end (deduped).
///    If the filtered list is empty the result is just the two public fallbacks.
///
/// This function is **pure** (no syscalls) and is public so tests can call it directly.
public func filterUpstreamDNS(
    _ discovered: [String],
    clusterDNS: String,
    podSubnet: String?,
    serviceSubnet: String?
) -> [String] {
    var seen = Set<String>()
    var result: [String] = []

    for raw in discovered {
        // Drop empty / whitespace-only entries — these would otherwise slip past the
        // loopback/IPv6 checks and emit a stray leading space in the forward line.
        let address = raw.trimmingCharacters(in: .whitespaces)
        guard !address.isEmpty else { continue }

        // Drop IPv6: presence of ":" is the simple heuristic.
        guard !address.contains(":") else { continue }

        // Drop loopback (127.0.0.0/8)
        guard !address.hasPrefix("127.") else { continue }

        // Drop link-local (169.254.0.0/16)
        guard !address.hasPrefix("169.254.") else { continue }

        // Drop exact cluster DNS IP
        guard address != clusterDNS else { continue }

        // Drop addresses inside podSubnet or serviceSubnet.
        // We accept both "a.b.c.0/24" (CIDR) and "a.b.c" (prefix) forms.
        // For robustness we extract the network prefix octets and prefix-match.
        if let subnet = podSubnet, addressInSubnet(address, subnet: subnet) { continue }
        if let subnet = serviceSubnet, addressInSubnet(address, subnet: subnet) { continue }

        // Deduplicate
        guard !seen.contains(address) else { continue }
        seen.insert(address)
        result.append(address)
    }

    // Append public fallbacks, deduped
    for fallback in ["1.1.1.1", "8.8.8.8"] {
        if !seen.contains(fallback) {
            seen.insert(fallback)
            result.append(fallback)
        }
    }

    return result
}

/// Returns true if `address` belongs to the given `subnet`.
///
/// Accepts subnets in CIDR notation ("10.96.0.0/12") or as a bare octet prefix ("10.96").
///
/// CIDR is matched at **bit precision**: the IPv4 is parsed to a `UInt32`, a mask of
/// `0xFFFFFFFF << (32 - N)` is derived from `/N`, and `(addr & mask) == (base & mask)`.
/// This correctly handles non-octet-aligned prefixes such as `/12` — e.g. 10.97.x.x and
/// 10.111.x.x both fall inside 10.96.0.0/12 (range 10.96.0.0 … 10.111.255.255), which a
/// naive octet-rounded compare would miss.
///
/// A bare prefix ("10.96", no `/N`) is matched as before: octet-level prefix comparison
/// over as many octets as the prefix supplies.
private func addressInSubnet(_ address: String, subnet: String) -> Bool {
    // CIDR form: bit-precise mask comparison.
    if let slashIdx = subnet.firstIndex(of: "/") {
        let base = String(subnet[..<slashIdx])
        guard let prefixLen = Int(subnet[subnet.index(after: slashIdx)...]),
              prefixLen >= 0, prefixLen <= 32,
              let addrInt = ipv4ToUInt32(address),
              let baseInt = ipv4ToUInt32(base)
        else {
            return false
        }
        // A UInt32 shift by 32 is undefined behavior, so special-case /0 (match-all).
        let mask: UInt32 = prefixLen == 0 ? 0 : (0xFFFF_FFFF << (32 - prefixLen))
        return (addrInt & mask) == (baseInt & mask)
    }

    // Bare prefix — compare as many octets as the prefix supplies.
    let baseOctets = subnet.components(separatedBy: ".")
    let addrOctets = address.components(separatedBy: ".")
    let octetsToCompare = baseOctets.count
    guard addrOctets.count >= octetsToCompare else {
        return false
    }
    for i in 0..<octetsToCompare where baseOctets[i] != addrOctets[i] {
        return false
    }
    return true
}

/// Parses a dotted-quad IPv4 string into a big-endian `UInt32`.
/// Returns `nil` if the string is not exactly four octets in `0...255`.
private func ipv4ToUInt32(_ address: String) -> UInt32? {
    let octets = address.components(separatedBy: ".")
    guard octets.count == 4 else { return nil }
    var result: UInt32 = 0
    for octet in octets {
        guard let value = UInt8(octet) else { return nil }
        result = (result << 8) | UInt32(value)
    }
    return result
}

// MARK: - Convenience

/// Discovers macOS host DNS resolvers, filters them for CoreDNS upstream use,
/// logs the chosen list, and returns it.
///
/// Composed from `discoverHostDNSResolvers()` + `filterUpstreamDNS(...)`.
/// Computed once at cluster start; dynamic re-discovery on network change is
/// deferred to future work.
public func resolveUpstreamDNS(
    clusterDNS: String,
    podSubnet: String?,
    serviceSubnet: String?,
    logger: Logger
) -> [String] {
    let discovered = discoverHostDNSResolvers()
    logger.debug("host DNS discovery raw", metadata: ["addresses": .array(discovered.map { .string($0) })])

    let upstreams = filterUpstreamDNS(
        discovered,
        clusterDNS: clusterDNS,
        podSubnet: podSubnet,
        serviceSubnet: serviceSubnet
    )
    logger.info("CoreDNS upstream resolvers chosen", metadata: ["upstreams": .array(upstreams.map { .string($0) })])
    return upstreams
}
