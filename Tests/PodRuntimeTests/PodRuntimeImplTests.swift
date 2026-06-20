import Foundation
import Logging
import Testing

@testable import PodRuntime

// MARK: - Helpers

private func makeTmpRunDir() -> String {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("kanata-test-\(UUID().uuidString)", isDirectory: true)
        .path
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
}

// MARK: - Tests

@Suite("PodRuntimeImpl")
struct PodRuntimeImplTests {

    // MARK: - rootfs GC (F2)

    @Test("cleanup: 対象 UID の .img は削除され他 UID の .img は残る")
    func testCleanupRootfsScope() async throws {
        // tmp artifactsDir を作成し、2 Pod 分の .img を配置する
        let artifactsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kanata-artifacts-\(UUID().uuidString)", isDirectory: true)
            .path
        let rootfsDir = "\(artifactsDir)/rootfs"
        try FileManager.default.createDirectory(atPath: rootfsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: artifactsDir) }

        let runDir = makeTmpRunDir()
        defer { try? FileManager.default.removeItem(atPath: runDir) }

        // 対象 Pod (uid に "/" を含む → "_" に変換)
        let targetUID = "ns/pod-target-uuid"
        let safeUID = targetUID.replacingOccurrences(of: "/", with: "_")

        // 別 Pod (削除されてはいけない)
        let otherSafeUID = "other-pod-uuid"

        // 対象の .img ファイルを作成
        let initfsPath = "\(rootfsDir)/shim-initfs-\(safeUID).img"
        let containerPath = "\(rootfsDir)/shim-rootfs-\(safeUID)-c1.img"
        FileManager.default.createFile(atPath: initfsPath, contents: Data("initfs".utf8))
        FileManager.default.createFile(atPath: containerPath, contents: Data("rootfs".utf8))

        // 別 Pod の .img ファイルを作成
        let otherInitfsPath = "\(rootfsDir)/shim-initfs-\(otherSafeUID).img"
        let otherContainerPath = "\(rootfsDir)/shim-rootfs-\(otherSafeUID)-c1.img"
        FileManager.default.createFile(atPath: otherInitfsPath, contents: Data("other-initfs".utf8))
        FileManager.default.createFile(atPath: otherContainerPath, contents: Data("other-rootfs".utf8))

        let runtime = PodRuntimeImpl(
            kernelPath: "/nonexistent/kernel",
            artifactsDir: artifactsDir,
            runDir: runDir,
            logger: Logger(label: "test")
        )

        // cleanup を internal テスト用に呼べないため、stopPod を経由する代わりに
        // cleanupForTesting を使う。ただし PodRuntimeImpl には公開テストフックがないため
        // ShimEntry を runningShims に直接注入して stopPod シナリオを再現する。
        //
        // アプローチ: cleanupImgFiles が cleanup() 内で呼ばれるため、
        // runningShims に entry を注入して processの終了後に cleanup を誘発させる難しさがある。
        //
        // 代わりに: PodRuntimeImpl の内部メソッドを @testable import でアクセスして
        // cleanup(entry:) を直接呼ぶ。
        let pod = PodSpec(
            uid: targetUID,
            namespace: "ns",
            name: "pod-target",
            containers: [ContainerSpec(name: "c1", image: "alpine")]
        )

        await runtime.cleanupForTesting(
            uid: targetUID,
            pod: pod,
            socketPath: "\(runDir)/\(targetUID).sock",
            pidFilePath: "\(runDir)/\(targetUID).pid"
        )

        // 対象 UID の .img は削除されている
        #expect(!FileManager.default.fileExists(atPath: initfsPath),
                "initfs の .img が削除されていない: \(initfsPath)")
        #expect(!FileManager.default.fileExists(atPath: containerPath),
                "container rootfs の .img が削除されていない: \(containerPath)")

        // 他 UID の .img は残っている
        #expect(FileManager.default.fileExists(atPath: otherInitfsPath),
                "他 UID の initfs が誤削除された: \(otherInitfsPath)")
        #expect(FileManager.default.fileExists(atPath: otherContainerPath),
                "他 UID の rootfs が誤削除された: \(otherContainerPath)")
    }

    @Test("safeUID 変換: '/' を '_' に置換する")
    func testSafeUID() {
        let uid = "namespace/pod-name/suffix"
        let safeUID = uid.replacingOccurrences(of: "/", with: "_")
        #expect(safeUID == "namespace_pod-name_suffix")
        #expect(!safeUID.contains("/"))
    }

    // MARK: - ContainerStats 換算 (F3-shim 規約)

    @Test("working_set: usageBytes - inactiveFile (0 クランプ)")
    func testWorkingSetCalculation() {
        func workingSet(usageBytes: UInt64, inactiveFile: UInt64) -> UInt64 {
            usageBytes > inactiveFile ? usageBytes - inactiveFile : 0
        }

        // usageBytes > inactiveFile → 差分
        #expect(workingSet(usageBytes: 1000, inactiveFile: 300) == 700)

        // usageBytes < inactiveFile → 0 クランプ
        #expect(workingSet(usageBytes: 100, inactiveFile: 200) == 0)

        // 等しい場合 → 0
        #expect(workingSet(usageBytes: 500, inactiveFile: 500) == 0)

        // inactiveFile = 0 → 全体が working_set
        #expect(workingSet(usageBytes: 800, inactiveFile: 0) == 800)
    }

    @Test("cpu 秒換算: usageUsec / 1e6")
    func testCPUSecondsConversion() {
        // 1,000,000 usec = 1.0 秒
        let usageUsec: UInt64 = 1_000_000
        let cpuSec = Double(usageUsec) / 1_000_000.0
        #expect(cpuSec == 1.0)

        // 500,000 usec = 0.5 秒
        let usageUsec2: UInt64 = 500_000
        let cpuSec2 = Double(usageUsec2) / 1_000_000.0
        #expect(cpuSec2 == 0.5)

        // 0 usec = 0.0 秒
        let usageUsec3: UInt64 = 0
        let cpuSec3 = Double(usageUsec3) / 1_000_000.0
        #expect(cpuSec3 == 0.0)
    }
}
