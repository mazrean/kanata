// Tests/ClusterManagerTests/SubnetAllocatorTests.swift

import Testing
@testable import ClusterManager

@Suite("SubnetAllocator")
struct SubnetAllocatorTests {

    @Test("使用済みなし → 192.168.100.0 を返す")
    func allocateFromEmpty() throws {
        let result = try SubnetAllocator.allocate(usedSubnets: [])
        #expect(result == "192.168.100.0")
    }

    @Test("100 が使用中 → 192.168.101.0 を返す")
    func allocateSkipsUsed() throws {
        let used: Set<String> = ["192.168.100.0"]
        let result = try SubnetAllocator.allocate(usedSubnets: used)
        #expect(result == "192.168.101.0")
    }

    @Test("100〜102 が使用中 → 192.168.103.0 を返す")
    func allocateFindsSmallestFree() throws {
        let used: Set<String> = ["192.168.100.0", "192.168.101.0", "192.168.102.0"]
        let result = try SubnetAllocator.allocate(usedSubnets: used)
        #expect(result == "192.168.103.0")
    }

    @Test("100〜199 がすべて使用中 → SubnetExhaustedError を throw")
    func allocateExhausted() throws {
        var used: Set<String> = []
        for n in 100...199 { used.insert("192.168.\(n).0") }
        #expect(throws: SubnetExhaustedError.self) {
            try SubnetAllocator.allocate(usedSubnets: used)
        }
    }

    @Test("free で集合から除去される")
    func freeRemovesEntry() {
        var used: Set<String> = ["192.168.100.0", "192.168.101.0"]
        SubnetAllocator.free(subnet: "192.168.100.0", from: &used)
        #expect(!used.contains("192.168.100.0"))
        #expect(used.contains("192.168.101.0"))
    }

    @Test("free → allocate で解放済みの穴が再利用される")
    func freeAndReallocate() throws {
        var used: Set<String> = ["192.168.100.0", "192.168.101.0"]
        SubnetAllocator.free(subnet: "192.168.100.0", from: &used)
        let result = try SubnetAllocator.allocate(usedSubnets: used)
        // 100 が解放されたので最小空きは 100 に戻る
        #expect(result == "192.168.100.0")
    }
}

@Suite("KubeletPortAllocator")
struct KubeletPortAllocatorTests {

    @Test("使用済みなし → 10250 を返す")
    func allocateFromEmpty() throws {
        let result = try KubeletPortAllocator.allocate(usedPorts: [])
        #expect(result == 10250)
    }

    @Test("10250 が使用中 → 10251 を返す")
    func allocateSkipsUsed() throws {
        let result = try KubeletPortAllocator.allocate(usedPorts: [10250])
        #expect(result == 10251)
    }

    @Test("10250〜10252 が使用中 → 10253 を返す (最小空き)")
    func allocateFindsSmallestFree() throws {
        let used: Set<Int> = [10250, 10251, 10252]
        let result = try KubeletPortAllocator.allocate(usedPorts: used)
        #expect(result == 10253)
    }

    @Test("10250 が開いていて 10251 だけ使用中 → 10250 を返す")
    func allocateGapReused() throws {
        // 10251 だけ使用中のとき最小空きは 10250
        let result = try KubeletPortAllocator.allocate(usedPorts: [10251])
        #expect(result == 10250)
    }

    @Test("10250〜10349 がすべて使用中 → PortExhaustedError を throw")
    func allocateExhausted() throws {
        let used = Set(10250...10349)
        #expect(throws: PortExhaustedError.self) {
            try KubeletPortAllocator.allocate(usedPorts: used)
        }
    }
}
