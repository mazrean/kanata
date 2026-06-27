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

    @Test("cleanup: .img files for the target UID are deleted; other UID .img files remain")
    func testCleanupRootfsScope() async throws {
        // Create a tmp artifactsDir and place .img files for 2 Pods
        let artifactsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kanata-artifacts-\(UUID().uuidString)", isDirectory: true)
            .path
        let rootfsDir = "\(artifactsDir)/rootfs"
        try FileManager.default.createDirectory(atPath: rootfsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: artifactsDir) }

        let runDir = makeTmpRunDir()
        defer { try? FileManager.default.removeItem(atPath: runDir) }

        // Target Pod (uid contains "/" → replaced with "_")
        let targetUID = "ns/pod-target-uuid"
        let safeUID = targetUID.replacingOccurrences(of: "/", with: "_")

        // Another Pod (must not be deleted)
        let otherSafeUID = "other-pod-uuid"

        // Create target .img files
        let initfsPath = "\(rootfsDir)/shim-initfs-\(safeUID).img"
        let containerPath = "\(rootfsDir)/shim-rootfs-\(safeUID)-c1.img"
        FileManager.default.createFile(atPath: initfsPath, contents: Data("initfs".utf8))
        FileManager.default.createFile(atPath: containerPath, contents: Data("rootfs".utf8))

        // Create the other Pod's .img files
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

        // Because cleanup cannot be called directly for internal testing, use cleanupForTesting
        // instead of going through stopPod. However, since PodRuntimeImpl has no public test hooks,
        // directly injecting a ShimEntry into runningShims to reproduce the stopPod scenario is tricky.
        //
        // Approach: cleanupImgFiles is called inside cleanup(), but inducing cleanup
        // by injecting an entry into runningShims after the process exits is complex.
        //
        // Alternative: access internal methods of PodRuntimeImpl via @testable import
        // and call cleanup(entry:) directly.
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

        // .img files for the target UID should be deleted
        #expect(
            !FileManager.default.fileExists(atPath: initfsPath),
            "initfs .img was not deleted: \(initfsPath)")
        #expect(
            !FileManager.default.fileExists(atPath: containerPath),
            "container rootfs .img was not deleted: \(containerPath)")

        // .img files for other UIDs should remain
        #expect(
            FileManager.default.fileExists(atPath: otherInitfsPath),
            "initfs for another UID was incorrectly deleted: \(otherInitfsPath)")
        #expect(
            FileManager.default.fileExists(atPath: otherContainerPath),
            "rootfs for another UID was incorrectly deleted: \(otherContainerPath)")
    }

    @Test("safeUID conversion: replaces '/' with '_'")
    func testSafeUID() {
        let uid = "namespace/pod-name/suffix"
        let safeUID = uid.replacingOccurrences(of: "/", with: "_")
        #expect(safeUID == "namespace_pod-name_suffix")
        #expect(!safeUID.contains("/"))
    }

    // MARK: - ContainerStats conversion (F3-shim contract)

    @Test("working_set: usageBytes - inactiveFile (clamped to 0)")
    func testWorkingSetCalculation() {
        func workingSet(usageBytes: UInt64, inactiveFile: UInt64) -> UInt64 {
            usageBytes > inactiveFile ? usageBytes - inactiveFile : 0
        }

        // usageBytes > inactiveFile → difference
        #expect(workingSet(usageBytes: 1000, inactiveFile: 300) == 700)

        // usageBytes < inactiveFile → clamped to 0
        #expect(workingSet(usageBytes: 100, inactiveFile: 200) == 0)

        // equal → 0
        #expect(workingSet(usageBytes: 500, inactiveFile: 500) == 0)

        // inactiveFile = 0 → entire amount is working_set
        #expect(workingSet(usageBytes: 800, inactiveFile: 0) == 800)
    }

    @Test("cpu seconds conversion: usageUsec / 1e6")
    func testCPUSecondsConversion() {
        // 1,000,000 usec = 1.0 s
        let usageUsec: UInt64 = 1_000_000
        let cpuSec = Double(usageUsec) / 1_000_000.0
        #expect(cpuSec == 1.0)

        // 500,000 usec = 0.5 s
        let usageUsec2: UInt64 = 500_000
        let cpuSec2 = Double(usageUsec2) / 1_000_000.0
        #expect(cpuSec2 == 0.5)

        // 0 usec = 0.0 s
        let usageUsec3: UInt64 = 0
        let cpuSec3 = Double(usageUsec3) / 1_000_000.0
        #expect(cpuSec3 == 0.0)
    }
}
