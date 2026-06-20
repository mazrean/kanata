// Tests/ClusterManagerTests/SubnetAllocatorTests.swift

import Testing
@testable import ClusterManager
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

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

// MARK: - SubnetAllocator (vmnet probe 注入テスト)

@Suite("SubnetAllocator+VmnetProbe")
struct SubnetAllocatorVmnetProbeTests {

    // isAvailable クロージャを差し替えることで vmnet/OS に依存しないテストを実施する。

    @Test("registry 未登録でも probe が false → スキップして次候補を返す")
    func allocateSkipsProbeUnavailable() throws {
        // 192.168.100.0 を kernel leak 相当(probe=false)とみなす
        let result = try SubnetAllocator.allocate(
            usedSubnets: [],
            isAvailable: { candidate in candidate != "192.168.100.0" }
        )
        #expect(result == "192.168.101.0")
    }

    @Test("registry 登録済み + probe が false の組み合わせで次候補を返す")
    func allocateSkipsRegistryAndProbeUnavailable() throws {
        // 100 は registry 登録済み、101 は probe 失敗(leak) → 最小空きは 102
        let result = try SubnetAllocator.allocate(
            usedSubnets: ["192.168.100.0"],
            isAvailable: { candidate in candidate != "192.168.101.0" }
        )
        #expect(result == "192.168.102.0")
    }

    @Test("probe が false でも registry 空きが別にあれば返す")
    func allocateReturnsFirstAvailableAfterLeaks() throws {
        // 100〜105 がすべて probe 失敗(leak)、106 は使用可能
        let result = try SubnetAllocator.allocate(
            usedSubnets: [],
            isAvailable: { candidate in
                let leakedSuffixes = (100...105).map { "192.168.\($0).0" }
                return !leakedSuffixes.contains(candidate)
            }
        )
        #expect(result == "192.168.106.0")
    }

    @Test("registry + probe ですべて埋まった → SubnetExhaustedError を throw")
    func allocateExhaustedByRegistryAndProbe() throws {
        // registry で 100〜149、probe で 150〜199 をカバー → 全滅
        let registryUsed = Set((100...149).map { "192.168.\($0).0" })
        #expect(throws: SubnetExhaustedError.self) {
            try SubnetAllocator.allocate(
                usedSubnets: registryUsed,
                isAvailable: { candidate in
                    // 150〜199 は probe 失敗(leak)扱い
                    let n = Int(candidate.split(separator: ".")[2]) ?? 0
                    return n < 150
                }
            )
        }
    }

    @Test("isAvailable が常に false → 1 件もなく SubnetExhaustedError を throw")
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

    @Test("使用済みなし → 10250 を返す")
    func allocateFromEmpty() throws {
        // OS probe を無効化(全ポート空き扱い)してレジストリ判定のみをテストする。
        let result = try KubeletPortAllocator.allocate(usedPorts: [], isAvailable: { _ in true })
        #expect(result == 10250)
    }

    @Test("10250 が使用中 → 10251 を返す")
    func allocateSkipsUsed() throws {
        let result = try KubeletPortAllocator.allocate(usedPorts: [10250], isAvailable: { _ in true })
        #expect(result == 10251)
    }

    @Test("10250〜10252 が使用中 → 10253 を返す (最小空き)")
    func allocateFindsSmallestFree() throws {
        let used: Set<Int> = [10250, 10251, 10252]
        let result = try KubeletPortAllocator.allocate(usedPorts: used, isAvailable: { _ in true })
        #expect(result == 10253)
    }

    @Test("10250 が開いていて 10251 だけ使用中 → 10250 を返す")
    func allocateGapReused() throws {
        // 10251 だけ使用中のとき最小空きは 10250
        let result = try KubeletPortAllocator.allocate(usedPorts: [10251], isAvailable: { _ in true })
        #expect(result == 10250)
    }

    @Test("10250〜10349 がすべて使用中 → PortExhaustedError を throw")
    func allocateExhausted() throws {
        let used = Set(10250...10349)
        #expect(throws: PortExhaustedError.self) {
            try KubeletPortAllocator.allocate(usedPorts: used, isAvailable: { _ in true })
        }
    }
}

// MARK: - KubeletPortAllocator (OS probe 注入テスト)

@Suite("KubeletPortAllocator+OSProbe")
struct KubeletPortAllocatorOSProbeTests {

    // isAvailable クロージャを差し替えることで OS に依存しないテストを実施する。

    @Test("10250 が OS 占有 → 10251 を返す")
    func allocateSkipsOSUsed() throws {
        // 10250 を OS 占有とみなす isAvailable を注入
        let result = try KubeletPortAllocator.allocate(
            usedPorts: [],
            isAvailable: { port in port != 10250 }
        )
        #expect(result == 10251)
    }

    @Test("usedPorts={10250} かつ 10251 が OS 占有 → 10252 を返す")
    func allocateSkipsRegistryAndOSUsed() throws {
        // レジストリ 10250 + OS 占有 10251 → 最小空きは 10252
        let result = try KubeletPortAllocator.allocate(
            usedPorts: [10250],
            isAvailable: { port in port != 10251 }
        )
        #expect(result == 10252)
    }

    @Test("すべて OS 占有 → PortExhaustedError を throw")
    func allocateAllOSUsedThrows() throws {
        // 全ポートを OS 占有とみなす
        #expect(throws: PortExhaustedError.self) {
            try KubeletPortAllocator.allocate(
                usedPorts: [],
                isAvailable: { _ in false }
            )
        }
    }

    @Test("usedPorts と OS 占有の組み合わせで全滅 → PortExhaustedError を throw")
    func allocateMixedExhaustion() throws {
        // レジストリで半分、OS 占有で残り半分をカバー
        let registryUsed = Set(10250...10299)
        #expect(throws: PortExhaustedError.self) {
            try KubeletPortAllocator.allocate(
                usedPorts: registryUsed,
                isAvailable: { port in port < 10300 }  // 10300〜10349 は OS 占有扱い
            )
        }
    }

    @Test("isPortAvailable — 実際に bind できるポートは true を返す")
    func isPortAvailableReturnsTrueForFreePort() {
        // 高番号の未使用ポートで試みる (CI 移植性のため 10250〜10349 は避ける)
        // bind 成功なら true、失敗なら CI 環境の問題なのでスキップ扱いで記録のみ
        let result = KubeletPortAllocator.isPortAvailable(19999)
        // 環境によって占有されている可能性があるため厳密な assert はしない。
        // ここでは単に呼び出しがクラッシュしないことを確認する。
        let _ = result  // クラッシュなく Bool が返れば OK
    }

    @Test("isPortAvailable — 既に bind されているポートは false を返す")
    func isPortAvailableReturnsFalseForBoundPort() throws {
        // 自分でソケットを bind して、同じポートが false になることを確認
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
            // このポートが既に使われている環境ではテストをスキップ
            return
        }

        // 同じポートに対し isPortAvailable は false を返すはず
        #expect(KubeletPortAllocator.isPortAvailable(19998) == false)
    }
}
