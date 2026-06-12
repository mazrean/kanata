// spike-s5-proc-net: S5-4 スパイク オーケストレータ
//
// apple/container (ReservedVmnetNetwork) の忠実再現:
//   - vmnet C API で network 作成 (disable_dhcp 付き)
//   - VM を一切起動しない (ownership 専任)
//   - raw xpc_object_t (vmnet_network_copy_serialization の戻り値) を
//     ファイルに分解せずそのまま複数回 vmnet_network_create_with_serialization に渡す
//
// S5-3 との差分:
//   1. このプロセスは VM を持たない
//   2. vmnet_network_configuration_disable_dhcp を呼ぶ
//   3. xpc_object_t をバイト列に分解せず raw のまま渡す
//      (NonisolatedInterfaceStrategy が additionalData.underlying をそのまま渡す通り)
//
// 実装方針 (クロスプロセス XPC):
//   proc-net が proc-a と proc-b を直接 Process.run で spawn する。
//   xpc_endpoint_t は pipe の write FD を使って xpc_connection_send_message で
//   子プロセスに渡すのが困難なため、まず同一プロセス内で raw xpc_object を
//   複数回 deserialize できるかを検証 (inproc フェーズ)。
//   → PASS なら XPC anonymous endpoint 経由のクロスプロセス確認に進む。

import ArgumentParser
import Containerization
import ContainerizationExtras
import ContainerizationOCI
import Foundation
import Logging
import SpikeSupport
import vmnet

@main
@available(macOS 26.0, *)
struct SpikeS5ProcNet: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "spike-s5-proc-net",
        abstract: "S5-4: vmnet 所有 + disable_dhcp + raw xpc_object 複数回 deserialize → VM 間 ping"
    )

    @Option(help: "アーティファクトディレクトリ")
    var artifactsDir: String = ".artifacts"

    @Option(help: "サブネット (x.x.x.0 形式)")
    var subnetStr: String = "192.168.109.0"

    @Option(help: "サブネットマスク")
    var maskStr: String = "255.255.255.0"

    @Option(help: "結果ファイルパス")
    var resultPath: String = "/tmp/s5-result.txt"

    mutating func run() async throws {
        var log = SpikeSupport.logger(label: "spike.s5.net")
        log.logLevel = .debug

        let artifacts = URL(fileURLWithPath: artifactsDir, isDirectory: true)
        let imagesDir = artifacts.appendingPathComponent("images", isDirectory: true)
        let rootfsDir  = artifacts.appendingPathComponent("rootfs", isDirectory: true)

        for dir in [imagesDir, rootfsDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        log.info("=== S5-4 Proc-Net 開始 ===")

        // ---- vmnet C API で network 作成 (disable_dhcp 付き) ----
        log.info("vmnet_network_configuration_create (VMNET_SHARED_MODE)")
        var configStatus: vmnet_return_t = .VMNET_FAILURE
        guard let config = vmnet_network_configuration_create(.VMNET_SHARED_MODE, &configStatus),
              configStatus == .VMNET_SUCCESS else {
            log.error("vmnet_network_configuration_create 失敗: \(configStatus)")
            throw ExitCode.failure
        }

        // apple/container の差分 1: disable_dhcp
        vmnet_network_configuration_disable_dhcp(config)
        log.info("  vmnet_network_configuration_disable_dhcp 呼び出し完了")

        var subnetAddr = in_addr()
        var subnetMask = in_addr()
        withUnsafeMutablePointer(to: &subnetAddr) { ptr in _ = inet_aton(subnetStr, ptr) }
        withUnsafeMutablePointer(to: &subnetMask) { ptr in _ = inet_aton(maskStr, ptr) }

        let subnetResult = withUnsafePointer(to: subnetAddr) { sa in
            withUnsafePointer(to: subnetMask) { sm in
                vmnet_network_configuration_set_ipv4_subnet(config, sa, sm)
            }
        }
        guard subnetResult == .VMNET_SUCCESS else {
            log.error("vmnet_network_configuration_set_ipv4_subnet 失敗: \(subnetResult)")
            throw ExitCode.failure
        }
        log.info("  サブネット設定: \(subnetStr)/\(maskStr)")

        var netStatus: vmnet_return_t = .VMNET_FAILURE
        guard let networkRef = vmnet_network_create(config, &netStatus), netStatus == .VMNET_SUCCESS else {
            log.error("vmnet_network_create 失敗: \(netStatus)")
            throw ExitCode.failure
        }
        log.info("  vmnet_network_create 成功")

        // ---- raw xpc_object_t を取得 (分解しない) ----
        // apple/container の差分 2: raw xpc_object_t のまま保持
        var serStatus: vmnet_return_t = .VMNET_FAILURE
        guard let rawXpcObj = vmnet_network_copy_serialization(networkRef, &serStatus),
              serStatus == .VMNET_SUCCESS else {
            log.error("vmnet_network_copy_serialization 失敗: \(serStatus)")
            throw ExitCode.failure
        }
        log.info("  vmnet_network_copy_serialization 成功: raw xpc_object_t 取得")

        // ---- フェーズ 1: 同一プロセス内で raw xpc_object_t を 2 回 deserialize ----
        // apple/container の NonisolatedInterfaceStrategy と同じ: additionalData.underlying をそのまま渡す
        log.info("--- フェーズ 1: raw xpc_object_t を 2 回 deserialize ---")

        var deserStatusA: vmnet_return_t = .VMNET_FAILURE
        guard let refARaw = vmnet_network_create_with_serialization(rawXpcObj, &deserStatusA),
              deserStatusA == .VMNET_SUCCESS else {
            log.error("deserialize A 失敗: \(deserStatusA)")
            throw ExitCode.failure
        }
        log.info("  refA 取得成功")
        // vmnet_network_ref (OpaquePointer) を Sendable として扱うため Box でラップ
        let refABox = VmnetRefBox(refARaw)

        var deserStatusB: vmnet_return_t = .VMNET_FAILURE
        guard let refBRaw = vmnet_network_create_with_serialization(rawXpcObj, &deserStatusB),
              deserStatusB == .VMNET_SUCCESS else {
            log.error("deserialize B 失敗: \(deserStatusB)")
            throw ExitCode.failure
        }
        log.info("  refB 取得成功")
        let refBBox = VmnetRefBox(refBRaw)

        // ---- VM-A / VM-B を NATNetworkInterface でブート ----
        let kernelPath = artifacts.appendingPathComponent("kernel/vmlinux")
        guard FileManager.default.fileExists(atPath: kernelPath.path) else {
            log.error("カーネルが見つからない: \(kernelPath.path)")
            throw ExitCode.failure
        }
        let kernel = Kernel(path: kernelPath, platform: .linuxArm)
        let store  = try ImageStore(path: imagesDir)

        let vminitRef = "ghcr.io/apple/containerization/vminit:0.33.4"
        let initImage = try await store.getInitImage(reference: vminitRef)

        let armPlatform = Platform(arch: "arm64", os: "linux")
        let alpineRef = "docker.io/library/alpine:latest"
        let alpineImage = try await store.pull(reference: alpineRef, platform: armPlatform)

        // VM-A セットアップ
        log.info("VM-A 起動中 (refA + NATNetworkInterface)")
        let initfsPathA = rootfsDir.appendingPathComponent("s5net-initfs-a.img")
        let rootfsPathA = rootfsDir.appendingPathComponent("s5net-rootfs-a.img")
        try? FileManager.default.removeItem(at: initfsPathA)
        try? FileManager.default.removeItem(at: rootfsPathA)
        let initfsMountA = try await initImage.initBlock(at: initfsPathA, for: .linuxArm)
        let rootfsMountA = try await EXT4Unpacker(blockSizeInBytes: 512).unpack(
            alpineImage, for: armPlatform, at: rootfsPathA)

        let ifaceA = NATNetworkInterface(
            ipv4Address: try CIDRv4("192.168.109.2/24"),
            ipv4Gateway: try IPv4Address("192.168.109.1"),
            reference: refABox.ref
        )
        let vmmA = VZVirtualMachineManager(kernel: kernel, initialFilesystem: initfsMountA)
        let podA = try LinuxPod("s5-net-a", vmm: vmmA, logger: log) { config in
            config.cpus = 1
            config.memoryInBytes = 256 * 1024 * 1024
            config.hostname = "s5-vm-a"
            config.interfaces = [ifaceA]
        }
        try await podA.addContainer("app", rootfs: rootfsMountA) { config in
            config.process.arguments = ["sh", "-c", "sleep infinity"]
            config.process.environmentVariables = [
                "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
            ]
        }
        try await podA.create()
        try await podA.startContainer("app")

        let ipResultA = try await runExecInPod(pod: podA, containerID: "app",
            args: ["ip", "addr", "show"], logger: log)
        log.info("VM-A ip addr:\n\(ipResultA.stdout)")
        let vmAIP = extractIP(from: ipResultA.stdout, prefix: "192.168.109.") ?? "192.168.109.2"
        log.info("  VM-A 実際の IP: \(vmAIP)")

        // VM-B セットアップ
        log.info("VM-B 起動中 (refB + NATNetworkInterface)")
        let initfsPathB = rootfsDir.appendingPathComponent("s5net-initfs-b.img")
        let rootfsPathB = rootfsDir.appendingPathComponent("s5net-rootfs-b.img")
        try? FileManager.default.removeItem(at: initfsPathB)
        try? FileManager.default.removeItem(at: rootfsPathB)
        let initfsMountB = try await initImage.initBlock(at: initfsPathB, for: .linuxArm)
        let rootfsMountB = try await EXT4Unpacker(blockSizeInBytes: 512).unpack(
            alpineImage, for: armPlatform, at: rootfsPathB)

        let ifaceB = NATNetworkInterface(
            ipv4Address: try CIDRv4("192.168.109.3/24"),
            ipv4Gateway: try IPv4Address("192.168.109.1"),
            reference: refBBox.ref
        )
        let vmmB = VZVirtualMachineManager(kernel: kernel, initialFilesystem: initfsMountB)
        let podB = try LinuxPod("s5-net-b", vmm: vmmB, logger: log) { config in
            config.cpus = 1
            config.memoryInBytes = 256 * 1024 * 1024
            config.hostname = "s5-vm-b"
            config.interfaces = [ifaceB]
        }
        try await podB.addContainer("app", rootfs: rootfsMountB) { config in
            config.process.arguments = ["sh", "-c", "sleep infinity"]
            config.process.environmentVariables = [
                "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
            ]
        }
        try await podB.create()
        try await podB.startContainer("app")

        let ipResultB = try await runExecInPod(pod: podB, containerID: "app",
            args: ["ip", "addr", "show"], logger: log)
        log.info("VM-B ip addr:\n\(ipResultB.stdout)")
        let vmBIP = extractIP(from: ipResultB.stdout, prefix: "192.168.109.") ?? "192.168.109.3"
        log.info("  VM-B 実際の IP: \(vmBIP)")

        // ---- VM-B → VM-A ping ----
        log.info("VM-B → VM-A ping 試行: \(vmAIP)")
        let pingResult = try await runExecInPod(pod: podB, containerID: "app",
            args: ["ping", "-c", "5", "-W", "2", vmAIP], logger: log)
        let pingPass = pingResult.exitCode == 0

        let summary = """
        === S5-4 結果 (inproc: raw xpc_object_t × 2 deserialize) ===
        ネットワーク: 192.168.109.0/24 (disable_dhcp 付き、C API 直接作成)
        VM-A IP: \(vmAIP) (refA + NATNetworkInterface)
        VM-B IP: \(vmBIP) (refB + NATNetworkInterface、同一 xpc_object_t から)
        ping VM-B → VM-A: \(pingPass ? "PASS" : "FAIL") (exit=\(pingResult.exitCode))
        ping stdout:
        \(pingResult.stdout.prefix(400))
        ---
        S5-4 inproc 判定: \(pingPass ? "PASS — raw xpc_object_t 再利用で同一 L2 確認" : "FAIL")
        """

        log.info("\(summary)")
        try summary.data(using: .utf8)?.write(to: URL(fileURLWithPath: resultPath))
        print(summary)

        log.info("VM-A / VM-B 停止")
        try await podA.stop()
        try await podB.stop()

        // ref / networkRef / rawXpcObj を生存させる
        _ = refABox
        _ = refBBox
        _ = networkRef
        _ = rawXpcObj

        log.info("=== S5-4 Proc-Net 完了 ===")

        if !pingPass {
            throw ExitCode.failure
        }
    }
}

// MARK: - helpers

/// vmnet_network_ref (OpaquePointer) を Swift Concurrency の sending 境界を越えて
/// 安全に渡すためのラッパー。実際のスレッド安全性はコード上で保証する。
final class VmnetRefBox: @unchecked Sendable {
    nonisolated(unsafe) let ref: vmnet_network_ref
    init(_ ref: vmnet_network_ref) { self.ref = ref }
}

func extractIP(from output: String, prefix: String) -> String? {
    for line in output.components(separatedBy: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("inet \(prefix)") {
            let parts = trimmed.components(separatedBy: " ")
            if parts.count >= 2 {
                return parts[1].components(separatedBy: "/").first
            }
        }
    }
    return nil
}

struct ExecResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

func runExecInPod(
    pod: LinuxPod,
    containerID: String,
    args: [String],
    logger: Logger
) async throws -> ExecResult {
    let stdoutAcc = DataAccumulator()
    let stderrAcc = DataAccumulator()
    let stdoutWriter = ClosureWriter { data in stdoutAcc.append(data) }
    let stderrWriter = ClosureWriter { data in stderrAcc.append(data) }

    let process = try await pod.execInContainer(containerID, processID: UUID().uuidString) { config in
        config.arguments = args
        config.environmentVariables = ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"]
        config.stdout = stdoutWriter
        config.stderr = stderrWriter
    }
    try await process.start()
    let status = try await process.wait()
    try await process.delete()
    return ExecResult(
        exitCode: status.exitCode,
        stdout: String(data: stdoutAcc.data, encoding: .utf8) ?? "",
        stderr: String(data: stderrAcc.data, encoding: .utf8) ?? ""
    )
}

final class DataAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var _data = Data()
    func append(_ d: Data) { lock.lock(); defer { lock.unlock() }; _data.append(d) }
    var data: Data { lock.lock(); defer { lock.unlock() }; return _data }
}

final class ClosureWriter: Writer, @unchecked Sendable {
    private let handler: @Sendable (Data) -> Void
    private let lock = NSLock()
    private var closed = false
    init(_ handler: @Sendable @escaping (Data) -> Void) { self.handler = handler }
    func write(_ data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        handler(data)
    }
    func close() throws { lock.lock(); defer { lock.unlock() }; closed = true }
}
