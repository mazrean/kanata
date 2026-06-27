import Darwin
import Foundation

/// Returns the primary IPv4 address of the host.
/// Searches in the order en0 → en1 → other non-loopback NICs and returns the first match.
/// Returns `nil` if no suitable address is found.
public func primaryIPv4Address() -> String? {
    let preferredInterfaces = ["en0", "en1"]
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0 else { return nil }
    defer { freeifaddrs(ifaddr) }

    var byName: [String: String] = [:]
    var ptr = ifaddr
    while let current = ptr {
        defer { ptr = current.pointee.ifa_next }
        let name = String(cString: current.pointee.ifa_name)
        guard let addr = current.pointee.ifa_addr,
            addr.pointee.sa_family == UInt8(AF_INET)
        else { continue }
        var sa = addr.pointee
        var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard
            getnameinfo(
                &sa, socklen_t(MemoryLayout<sockaddr_in>.size),
                &buf, socklen_t(buf.count),
                nil, 0, NI_NUMERICHOST
            ) == 0
        else { continue }
        let ip = String(bytes: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, encoding: .utf8) ?? ""
        guard ip != "127.0.0.1" else { continue }
        byName[name] = ip
    }

    for iface in preferredInterfaces {
        if let ip = byName[iface] { return ip }
    }
    return byName.values.first
}
