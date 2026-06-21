// Sources/GatewayVM/VIPAllocator.swift
//
// VIP allocator for LoadBalancer Services.
//
// The VIP pool is the address range produced by replacing the last octet of podSubnet with start..end.
// Maintains a Set of allocated VIPs to prevent double-allocation.
//
// Since the caller (ServiceStatusReconciler) always invokes this inside an actor context,
// this type holds no locks and is a pure value-management object.
// It is a struct under the assumption that it is never exposed outside actor boundaries.

import Foundation

// MARK: - VIPAllocator

/// Struct that manages allocation and release of LoadBalancer Service VIPs.
///
/// Held internally by ServiceStatusReconciler (actor) and operated under that actor's
/// exclusive access. Thread safety is guaranteed by the caller.
public struct VIPAllocator {

    // MARK: - Internal state

    /// Full list of IPs available as the pool (in start..end order)
    private let pool: [String]

    /// Currently allocated VIP set
    private var allocated: Set<String> = []

    // MARK: - init

    /// - Parameters:
    ///   - subnet: Subnet string (format: "192.168.<N>.0").
    ///   - start:  Start value of the last octet (inclusive). Default 200.
    ///   - end:    End value of the last octet (inclusive). Default 250.
    public init(subnet: String, start: Int = 200, end: Int = 250) {
        // Inlines the same logic as ClusterPaths.loadBalancerVIPs.
        guard start <= end else {
            self.pool = []
            return
        }
        var parts = subnet.split(separator: ".").map(String.init)
        guard parts.count == 4 else {
            self.pool = []
            return
        }
        self.pool = (start...end).map { octet in
            parts[3] = "\(octet)"
            return parts.joined(separator: ".")
        }
    }

    // MARK: - Public API

    /// Allocates one unused VIP from the pool and returns it. Returns nil when the pool is exhausted.
    public mutating func allocate() -> String? {
        for vip in pool where !allocated.contains(vip) {
            allocated.insert(vip)
            return vip
        }
        return nil
    }

    /// Releases an allocated VIP back to the pool. No-op if the VIP was not allocated.
    public mutating func release(_ vip: String) {
        allocated.remove(vip)
    }

    /// Returns whether the VIP is currently allocated.
    public func isAllocated(_ vip: String) -> Bool {
        allocated.contains(vip)
    }

    /// Returns the set of currently allocated VIPs.
    public var allocatedVIPs: Set<String> {
        allocated
    }
}
