// Sources/ClusterManager/SubnetAllocator.swift
//
// Exclusively allocates subnets in the range 192.168.100.0/24 - 192.168.199.0/24.
// kubelet port (10250-10349) allocation is also managed in this file.
// Pure functions that receive the used set from the caller (ClusterRegistry actor).

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Allocates subnets in "192.168.<N>.0/24" format in the range N=100-199.
/// Does not depend on ClusterRegistry; receives a used set and purely determines the minimum free value.
public struct SubnetAllocator: Sendable {

    /// Returns the next free subnet based on the set of in-use subnets (in "192.168.<N>.0" format).
    /// The scan range for N is 100-199.
    ///
    /// The `isAvailable` closure can be replaced to inject OS/vmnet-level probing.
    /// The default implementation is `{ _ in true }` (registry check only);
    /// pass `VmnetNetworkOwner.isSubnetAvailable` from the caller to perform vmnet probing.
    ///
    /// - Parameters:
    ///   - usedSubnets: Set of subnet strings for registered clusters.
    ///   - isAvailable: Closure that determines whether a subnet is available at the OS/vmnet level.
    ///     Defaults to always returning `true` (registry check only).
    ///     Can be replaced in tests to verify without depending on vmnet.
    /// - Returns: The smallest available subnet string in "192.168.<N>.0" format.
    /// - Throws: `SubnetExhaustedError` — when N=100-199 are all occupied by registry/probe.
    public static func allocate(
        usedSubnets: Set<String>,
        isAvailable: (String) -> Bool = { _ in true }
    ) throws -> String {
        for network in 100...199 {
            let candidate = "192.168.\(network).0"
            if !usedSubnets.contains(candidate) && isAvailable(candidate) {
                return candidate
            }
        }
        throw SubnetExhaustedError(
            description: "all subnets in 192.168.100.0/24–192.168.199.0/24 are in use or unavailable (100 clusters maximum)"
        )
    }

    /// Removes a subnet string from the in-use set.
    ///
    /// Because actual release is automatically reflected when the cluster is removed from ClusterRegistry,
    /// this method is primarily for test use.
    ///
    /// - Parameters:
    ///   - subnet: Subnet string to release (e.g., "192.168.105.0").
    ///   - usedSubnets: The in-use set to update.
    public static func free(subnet: String, from usedSubnets: inout Set<String>) {
        usedSubnets.remove(subnet)
    }
}

/// Error thrown when `SubnetAllocator.allocate(usedSubnets:)` cannot find a free subnet.
public struct SubnetExhaustedError: Error, CustomStringConvertible {
    public let description: String

    public init(description: String) {
        self.description = description
    }
}

// MARK: - KubeletPortAllocator

/// Allocates kubelet HTTPS ports in the range 10250-10349.
/// Each cluster occupies a contiguous port band `[base, base+nodeCount)` of `nodeCount` ports.
/// Does not depend on ClusterRegistry; receives a used set and purely determines the minimum free band.
public struct KubeletPortAllocator: Sendable {

    /// Checks whether the specified port is available at the OS level.
    ///
    /// Attempts to bind to `0.0.0.0:port` with a POSIX TCP socket.
    /// `SO_REUSEADDR` is not set, so returns false if another process is already listening.
    /// kubelet listens on `0.0.0.0`, so the probe uses `INADDR_ANY`.
    ///
    /// - Parameter port: Port number to check.
    /// - Returns: `true` if bind succeeds (port is free); `false` on `EADDRINUSE` or other error.
    public static func isPortAvailable(_ port: Int) -> Bool {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        defer { close(sock) }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    /// Returns the next free port based on the in-use port set and OS occupancy. Scan range is 10250-10349.
    ///
    /// In addition to registry-registered ports, also avoids ports already listening at the OS level
    /// (e.g., old singleton launchd jobs).
    ///
    /// - Parameters:
    ///   - usedPorts: Set of kubeletPort values for registered clusters.
    ///   - isAvailable: Closure that determines whether a port is available on the OS.
    ///     Defaults to using `isPortAvailable(_:)`; can be replaced in tests to avoid OS dependency.
    /// - Returns: The smallest free port number.
    /// - Throws: `PortExhaustedError` — when 10250-10349 are all occupied by the registry or the OS.
    public static func allocate(
        usedPorts: Set<Int>,
        isAvailable: (Int) -> Bool = { isPortAvailable($0) }
    ) throws -> Int {
        for port in 10250...10349 {
            if !usedPorts.contains(port) && isAvailable(port) {
                return port
            }
        }
        throw PortExhaustedError(
            description: "all kubelet ports in 10250–10349 are in use (100 clusters maximum); no free port found after excluding OS-occupied ports"
        )
    }

    /// Allocates the base of a contiguous port band `[base, base+nodeCount)` of `nodeCount` ports for a cluster.
    ///
    /// Scans from 10250 and returns the smallest base that does not overlap any existing cluster's band.
    /// Each cluster persists the base as `ClusterDescriptor.kubeletPort`;
    /// node i's port is derived as `base + i` (control-plane=base, worker1=base+1, …).
    ///
    /// - Parameters:
    ///   - usedPorts: Set of kubeletPort (= base) values for registered clusters.
    ///     Band width is determined by `usedNodeCounts[base]`; bases without an entry are treated as count=1 (backward compatibility).
    ///   - usedNodeCounts: Dictionary of base -> nodeCount for each cluster. Defaults to treating all clusters as count=1.
    ///   - count: Number of consecutive ports to reserve (= cluster nodeCount). Default 1.
    ///   - isAvailable: Closure that determines whether a port is available on the OS. Replaceable in tests.
    /// - Returns: The base port number of the allocated band.
    /// - Throws: `PortExhaustedError` — when no contiguous free band of `count` ports can be found in 10250-10349.
    public static func allocateBand(
        usedPorts: Set<Int>,
        usedNodeCounts: [Int: Int] = [:],
        count: Int = 1,
        isAvailable: (Int) -> Bool = { isPortAvailable($0) }
    ) throws -> Int {
        var candidate = 10250
        while candidate + count - 1 <= 10349 {
            // Check whether the band candidate..candidate+count-1 overlaps any existing cluster's band.
            // Each existing cluster occupies [base, base+nodeCount).
            let bandEnd = candidate + count  // exclusive

            // Check for overlap with each existing cluster's band
            var conflicts = false
            for existingBase in usedPorts {
                let existingCount = usedNodeCounts[existingBase] ?? 1
                let existingEnd = existingBase + existingCount  // exclusive
                // Overlap condition for intervals [candidate, bandEnd) and [existingBase, existingEnd)
                if candidate < existingEnd && bandEnd > existingBase {
                    conflicts = true
                    // On conflict, jump to the end of the existing band
                    candidate = existingEnd
                    break
                }
            }
            if conflicts { continue }

            // OS probe: verify all ports in the band are free
            let allAvailable = (candidate..<bandEnd).allSatisfy { isAvailable($0) }
            if allAvailable {
                return candidate
            }
            candidate += 1
        }
        throw PortExhaustedError(
            description:
                "cannot find \(count) consecutive free kubelet ports in 10250–10349; no free band found after excluding existing cluster bands and OS-occupied ports"
        )
    }
}

/// Error thrown when `KubeletPortAllocator.allocate(usedPorts:)` cannot find a free port.
public struct PortExhaustedError: Error, CustomStringConvertible {
    public let description: String

    public init(description: String) {
        self.description = description
    }
}
