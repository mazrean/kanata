// VmnetSupport — reusable library layer for owning a vmnet network (M23 Stage A)
//
// Origin: extracted from kanata-netd/main.swift's createNetwork / read-back /
// CFRelease graceful release. The netd process is reduced to a thin main that uses this type.
//
// Goal: under the ADR-0022 integration plan, the run-node process itself owns one vmnet
// network and can attach all pods in that cluster to NATNetworkInterface(reference:) on
// the same ref. This extracts the responsibility of "create and own a network, then CFRelease
// it exactly once at the end" in a process-independent way.
//
// Faithful reproduction of the Containerization (apple/container) VmnetNetwork.swift pattern:
//   1. Always call vmnet_network_configuration_disable_dhcp
//   2. Pass the gateway address (.1) and mask to set_ipv4_subnet
//      (passing the network address .0 prevents the host bridge inet from appearing)
//   3. Read back vmnet_network_get_ipv4_subnet → compute .0 with s_addr & mask
//   4. gateway = .0 + 1

import Darwin
import Foundation
import vmnet

// vmnet_network_ref is a struct vmnet_network * without the CF_BRIDGED_TYPE annotation,
// so it is outside Swift ARC management. Following vmnet.h
// "Use CFRelease() to release the network object", call the C symbol directly.
@_silgen_name("CFRelease")
private func _cfRelease(_ cf: UnsafeRawPointer)

/// Wrapper for carrying a vmnet_network_ref across Sendable boundaries.
///
/// `ref` is a raw pointer outside CF automatic management and is not tracked by ARC.
/// Ensuring it is not simultaneously destroyed from multiple Tasks is the caller's responsibility.
/// The canonical way to create and release it is through `VmnetNetworkOwner`.
public final class VmnetRefBox: @unchecked Sendable {
    public nonisolated(unsafe) let ref: vmnet_network_ref
    public init(_ ref: vmnet_network_ref) { self.ref = ref }
}

/// Error from vmnet network creation. Carries `vmnet_return_t` directly.
public struct VmnetError: Error, CustomStringConvertible {
    public let message: String
    public let status: vmnet_return_t?
    public init(_ message: String, status: vmnet_return_t? = nil) {
        self.message = message
        self.status = status
    }
    public var description: String {
        if let status { return "\(message) (status=\(status))" }
        return message
    }
}

/// Type that creates and owns a vmnet network via `vmnet_network_create` and releases it gracefully.
///
/// 1 instance = 1 `vmnet_network_ref` = 1 vmnet reservation. Sharing the same ref with N
/// `NATNetworkInterface(reference:)` instances keeps the reservation at 1
/// (proven by spike-m23-vmnet-census).
///
/// Release by calling `release()` or leave it to deinit. Double-release is guarded by a flag.
/// When calling from a SIGTERM handler etc., stop VMs first, then call `release()`
/// (VM → network ordering must be respected).
@available(macOS 26.0, *)
public final class VmnetNetworkOwner: @unchecked Sendable {
    /// The owned vmnet_network_ref. Passed to NATNetworkInterface(reference:).
    public nonisolated(unsafe) let ref: vmnet_network_ref
    /// The network address (.0) actually assigned by vmnet (from read-back).
    public let actualSubnet: String
    /// The actual subnet mask.
    public let actualMask: String
    /// The gateway IP assigned to the host bridge (= actualSubnet .1).
    public let actualGateway: String

    private let lock = NSLock()
    private var released = false

    private init(ref: vmnet_network_ref, actualSubnet: String, actualMask: String, actualGateway: String) {
        self.ref = ref
        self.actualSubnet = actualSubnet
        self.actualMask = actualMask
        self.actualGateway = actualGateway
    }

    /// Creates a `VmnetRefBox`. Used to pass the ref along the injection path (PodHost).
    public func makeRefBox() -> VmnetRefBox { VmnetRefBox(ref) }

    /// Creates and takes ownership of a new vmnet network.
    ///
    /// - Parameters:
    ///   - subnet: Hint subnet (x.x.x.0 format). The fourth octet is converted to 1
    ///             and passed as the gateway to set_ipv4_subnet.
    ///   - mask: Subnet mask (e.g. 255.255.255.0).
    /// - Returns: A `VmnetNetworkOwner` that owns the created network.
    public static func create(subnet: String, mask: String) throws -> VmnetNetworkOwner {
        var configStatus: vmnet_return_t = .VMNET_FAILURE
        guard let config = vmnet_network_configuration_create(.VMNET_SHARED_MODE, &configStatus),
              configStatus == .VMNET_SUCCESS else {
            throw VmnetError("vmnet_network_configuration_create failed", status: configStatus)
        }

        // Required by apple/container: disable_dhcp
        vmnet_network_configuration_disable_dhcp(config)

        // Pass the gateway address (.1) and mask to set_ipv4_subnet.
        var gatewayAddr = in_addr()
        var maskAddr = in_addr()
        let gatewayStr = subnetToGateway(subnet)
        guard inet_pton(AF_INET, gatewayStr, &gatewayAddr) == 1 else {
            throw VmnetError("inet_pton failed: gateway=\(gatewayStr)")
        }
        guard inet_pton(AF_INET, mask, &maskAddr) == 1 else {
            throw VmnetError("inet_pton failed: mask=\(mask)")
        }
        let subnetResult = vmnet_network_configuration_set_ipv4_subnet(config, &gatewayAddr, &maskAddr)
        guard subnetResult == .VMNET_SUCCESS else {
            throw VmnetError("vmnet_network_configuration_set_ipv4_subnet failed", status: subnetResult)
        }

        var netStatus: vmnet_return_t = .VMNET_FAILURE
        guard let networkRef = vmnet_network_create(config, &netStatus), netStatus == .VMNET_SUCCESS else {
            throw VmnetError("vmnet_network_create failed", status: netStatus)
        }

        let (actualSubnet, actualMask, actualGateway) = readBack(networkRef)
        return VmnetNetworkOwner(ref: networkRef, actualSubnet: actualSubnet,
                                 actualMask: actualMask, actualGateway: actualGateway)
    }

    /// Reads back the subnet/mask actually assigned by vmnet and determines the
    /// network address (.0) and gateway (.1). Same pattern as Containerization getSubnetV4.
    public static func readBack(_ networkRef: vmnet_network_ref) -> (subnet: String, mask: String, gateway: String) {
        var rawSubnet = in_addr()
        var rawMask = in_addr()
        vmnet_network_get_ipv4_subnet(networkRef, &rawSubnet, &rawMask)

        let subnetU32 = UInt32(bigEndian: rawSubnet.s_addr)
        let maskU32   = UInt32(bigEndian: rawMask.s_addr)
        let networkU32 = subnetU32 & maskU32   // network address (.0)
        let gatewayU32 = networkU32 + 1         // gateway (.1)

        return (u32ToIPString(networkU32), u32ToIPString(maskU32), u32ToIPString(gatewayU32))
    }

    /// Releases the vmnet_network_ref exactly once via CFRelease (with double-release guard).
    /// Stop all VMs before calling this.
    public func release() {
        let shouldRelease: Bool = lock.withLock {
            if released { return false }
            released = true
            return true
        }
        guard shouldRelease else { return }
        _cfRelease(UnsafeRawPointer(ref))
    }

    deinit {
        // Release here if release() was not called explicitly.
        let shouldRelease: Bool = lock.withLock {
            if released { return false }
            released = true
            return true
        }
        if shouldRelease {
            _cfRelease(UnsafeRawPointer(ref))
        }
    }

    /// Non-destructively probes whether a candidate subnet is available in the vmnet kernel.
    ///
    /// Attempts `vmnet_network_create` once; if it succeeds and the read-back matches,
    /// releases immediately (leaving no reservation) and returns `true`.
    /// Returns `false` if create fails (VMNET_FAILURE = in use) or the read-back does not match
    /// (kernel assigned a different subnet = hint is already in use).
    ///
    /// - Parameters:
    ///   - subnet: The network address to check (x.x.x.0 format).
    ///   - mask: Subnet mask (e.g. "255.255.255.0").
    /// - Returns: `true` if the subnet is available; `false` if it is leaked or in use in the kernel.
    public static func isSubnetAvailable(subnet: String, mask: String = "255.255.255.0") -> Bool {
        guard let owner = try? create(subnet: subnet, mask: mask) else {
            // vmnet_network_create failed = in use
            return false
        }
        // Verify the actually assigned subnet via read-back.
        // If the hint is in use, the kernel assigns a different subnet (mismatch).
        let available = owner.actualSubnet == subnet
        // Always release regardless of match or mismatch, leaving no reservation.
        owner.release()
        return available
    }
}

// MARK: - IP helpers

/// Converts the fourth octet of a hint subnet (x.x.x.0) to 1 and returns the gateway address.
public func subnetToGateway(_ subnet: String) -> String {
    let octets = subnet.components(separatedBy: ".")
    guard octets.count == 4 else { return subnet }
    return "\(octets[0]).\(octets[1]).\(octets[2]).1"
}

/// Converts a UInt32 (host byte order) to a "x.x.x.x" dotted-decimal string.
public func u32ToIPString(_ value: UInt32) -> String {
    var addr = in_addr(s_addr: value.bigEndian)
    var buf = [UInt8](repeating: 0, count: Int(INET_ADDRSTRLEN))
    inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN))
    let end = buf.firstIndex(of: 0) ?? buf.endIndex
    return String(decoding: buf[..<end], as: UTF8.self)
}
