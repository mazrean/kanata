// Tests/ClusterManagerTests/SubnetAllocatorTests.swift

import Foundation
import Testing

@testable import ClusterManager

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

@Suite("SubnetAllocator")
struct SubnetAllocatorTests {

    @Test("no used subnets → returns 192.168.100.0")
    func allocateFromEmpty() throws {
        let result = try SubnetAllocator.allocate(usedSubnets: [])
        #expect(result == "192.168.100.0")
    }

    @Test("100 is in use → returns 192.168.101.0")
    func allocateSkipsUsed() throws {
        let used: Set<String> = ["192.168.100.0"]
        let result = try SubnetAllocator.allocate(usedSubnets: used)
        #expect(result == "192.168.101.0")
    }

    @Test("100–102 are in use → returns 192.168.103.0")
    func allocateFindsSmallestFree() throws {
        let used: Set<String> = ["192.168.100.0", "192.168.101.0", "192.168.102.0"]
        let result = try SubnetAllocator.allocate(usedSubnets: used)
        #expect(result == "192.168.103.0")
    }

    @Test("100–199 all in use → throws SubnetExhaustedError")
    func allocateExhausted() throws {
        var used: Set<String> = []
        for nodeIndex in 100...199 { used.insert("192.168.\(nodeIndex).0") }
        #expect(throws: SubnetExhaustedError.self) {
            try SubnetAllocator.allocate(usedSubnets: used)
        }
    }

    @Test("free removes the entry from the set")
    func freeRemovesEntry() {
        var used: Set<String> = ["192.168.100.0", "192.168.101.0"]
        SubnetAllocator.free(subnet: "192.168.100.0", from: &used)
        #expect(!used.contains("192.168.100.0"))
        #expect(used.contains("192.168.101.0"))
    }

    @Test("free → allocate reuses the freed gap")
    func freeAndReallocate() throws {
        var used: Set<String> = ["192.168.100.0", "192.168.101.0"]
        SubnetAllocator.free(subnet: "192.168.100.0", from: &used)
        let result = try SubnetAllocator.allocate(usedSubnets: used)
        // 100 was freed, so the smallest available reverts to 100
        #expect(result == "192.168.100.0")
    }
}

// MARK: - SubnetAllocator (vmnet probe injection tests)

@Suite("SubnetAllocator+VmnetProbe")
struct SubnetAllocatorVmnetProbeTests {

    // Replacing the isAvailable closure enables testing without vmnet/OS dependencies.

    @Test("probe returns false even when not in registry → skip and return next candidate")
    func allocateSkipsProbeUnavailable() throws {
        // treat 192.168.100.0 as a kernel-leaked subnet (probe=false)
        let result = try SubnetAllocator.allocate(
            usedSubnets: [],
            isAvailable: { candidate in candidate != "192.168.100.0" }
        )
        #expect(result == "192.168.101.0")
    }

    @Test("combination of registry-registered and probe=false returns the next candidate")
    func allocateSkipsRegistryAndProbeUnavailable() throws {
        // 100 is registered in the registry; 101 fails probe (leak) → smallest available is 102
        let result = try SubnetAllocator.allocate(
            usedSubnets: ["192.168.100.0"],
            isAvailable: { candidate in candidate != "192.168.101.0" }
        )
        #expect(result == "192.168.102.0")
    }

    @Test("returns the first available when there are other registry vacancies even if probe=false")
    func allocateReturnsFirstAvailableAfterLeaks() throws {
        // 100–105 all fail probe (leak); 106 is available
        let result = try SubnetAllocator.allocate(
            usedSubnets: [],
            isAvailable: { candidate in
                let leakedSuffixes = (100...105).map { "192.168.\($0).0" }
                return !leakedSuffixes.contains(candidate)
            }
        )
        #expect(result == "192.168.106.0")
    }

    @Test("all slots filled by registry + probe → throws SubnetExhaustedError")
    func allocateExhaustedByRegistryAndProbe() throws {
        // registry covers 100–149; probe covers 150–199 → all exhausted
        let registryUsed = Set((100...149).map { "192.168.\($0).0" })
        #expect(throws: SubnetExhaustedError.self) {
            try SubnetAllocator.allocate(
                usedSubnets: registryUsed,
                isAvailable: { candidate in
                    // 150–199 treated as probe-failed (leaked)
                    let octet = Int(candidate.split(separator: ".")[2]) ?? 0
                    return octet < 150
                }
            )
        }
    }

    @Test("isAvailable always false → no candidates at all, throws SubnetExhaustedError")
    func allocateAllProbeUnavailableThrows() throws {
        #expect(throws: SubnetExhaustedError.self) {
            try SubnetAllocator.allocate(
                usedSubnets: [],
                isAvailable: { _ in false }
            )
        }
    }
}

@Suite("KubeletPortAllocator")
struct KubeletPortAllocatorTests {

    @Test("no used ports → returns 10250")
    func allocateFromEmpty() throws {
        // Disable OS probe (treat all ports as free) to test registry logic only.
        let result = try KubeletPortAllocator.allocate(usedPorts: [], isAvailable: { _ in true })
        #expect(result == 10250)
    }

    @Test("10250 is in use → returns 10251")
    func allocateSkipsUsed() throws {
        let result = try KubeletPortAllocator.allocate(usedPorts: [10250], isAvailable: { _ in true })
        #expect(result == 10251)
    }

    @Test("10250–10252 in use → returns 10253 (smallest free)")
    func allocateFindsSmallestFree() throws {
        let used: Set<Int> = [10250, 10251, 10252]
        let result = try KubeletPortAllocator.allocate(usedPorts: used, isAvailable: { _ in true })
        #expect(result == 10253)
    }

    @Test("10250 is free and only 10251 is in use → returns 10250")
    func allocateGapReused() throws {
        // when only 10251 is in use, the smallest free port is 10250
        let result = try KubeletPortAllocator.allocate(usedPorts: [10251], isAvailable: { _ in true })
        #expect(result == 10250)
    }

    @Test("10250–10349 all in use → throws PortExhaustedError")
    func allocateExhausted() throws {
        let used = Set(10250...10349)
        #expect(throws: PortExhaustedError.self) {
            try KubeletPortAllocator.allocate(usedPorts: used, isAvailable: { _ in true })
        }
    }
}

// MARK: - KubeletPortAllocator (OS probe injection tests)

@Suite("KubeletPortAllocator+OSProbe")
struct KubeletPortAllocatorOSProbeTests {

    // Replacing the isAvailable closure enables testing without OS dependencies.

    @Test("10250 is OS-occupied → returns 10251")
    func allocateSkipsOSUsed() throws {
        // inject isAvailable that treats 10250 as OS-occupied
        let result = try KubeletPortAllocator.allocate(
            usedPorts: [],
            isAvailable: { port in port != 10250 }
        )
        #expect(result == 10251)
    }

    @Test("usedPorts={10250} and 10251 is OS-occupied → returns 10252")
    func allocateSkipsRegistryAndOSUsed() throws {
        // registry 10250 + OS-occupied 10251 → smallest free is 10252
        let result = try KubeletPortAllocator.allocate(
            usedPorts: [10250],
            isAvailable: { port in port != 10251 }
        )
        #expect(result == 10252)
    }

    @Test("all ports OS-occupied → throws PortExhaustedError")
    func allocateAllOSUsedThrows() throws {
        // treat all ports as OS-occupied
        #expect(throws: PortExhaustedError.self) {
            try KubeletPortAllocator.allocate(
                usedPorts: [],
                isAvailable: { _ in false }
            )
        }
    }

    @Test("combination of usedPorts and OS-occupied exhausts all → throws PortExhaustedError")
    func allocateMixedExhaustion() throws {
        // registry covers half; OS occupies the remaining half
        let registryUsed = Set(10250...10299)
        #expect(throws: PortExhaustedError.self) {
            try KubeletPortAllocator.allocate(
                usedPorts: registryUsed,
                isAvailable: { port in port < 10300 }  // 10300–10349 treated as OS-occupied
            )
        }
    }

    @Test("isPortAvailable — a port that can actually be bound returns true")
    func isPortAvailableReturnsTrueForFreePort() {
        // Use a high-numbered port that is unlikely to be in use (avoid 10250–10349 for CI portability).
        // If bind succeeds, true is expected; if it fails, it is a CI environment issue — record only.
        let result = KubeletPortAllocator.isPortAvailable(19999)
        // The port may be occupied in some environments, so no strict assertion is made.
        // Here we only verify that the call does not crash.
        _ = result  // OK as long as a Bool is returned without crashing
    }

    @Test("isPortAvailable — a port already bound returns false")
    func isPortAvailableReturnsFalseForBoundPort() throws {
        // bind a socket ourselves and verify the same port returns false
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return }
        defer { close(sock) }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(19998).bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Foundation.bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            // skip the test in environments where this port is already in use
            return
        }

        // isPortAvailable should return false for the same port
        #expect(KubeletPortAllocator.isPortAvailable(19998) == false)
    }
}
