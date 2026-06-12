// spike-s5-proc-a: S5 スパイク プロセス A
//
// 役割:
//   S5-1/S5-2: (前回実験で VMNET_FAILURE / private reference と判明)
//   S5-3: vmnet C API 直接呼び出し + NATNetworkInterface によるクロスプロセス共有の検証
//     1. vmnet C API で vmnet_network_ref を作成 (VMNET_SHARED_MODE、サブネット指定)
//     2. vmnet_network_copy_serialization で xpc_object に serialize
//     3. xpc_object のバイト列をファイルに書き出し (proc-b が読む)
//     4. VM-A を NATNetworkInterface(reference:) でブート
//     5. VM-A の IP を FIFO に書き込む
//     6. proc-b の完了を待って VM-A を停止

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
struct SpikeS5ProcA: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "spike-s5-proc-a",
        abstract: "S5-3 スパイク プロセス A: vmnet C API + NATNetworkInterface + serialization"
    )

    @Option(help: "アーティファクトディレクトリ")
    var artifactsDir: String = ".artifacts"

    @Option(help: "VM-A の IP を書き込む FIFO パス")
    var fifoPath: String = "/tmp/s5-fifo"

    @Option(help: "proc-b の完了通知を受け取る FIFO パス")
    var doneFifoPath: String = "/tmp/s5-done-fifo"

    @Option(help: "serialization blob の書き出しパス")
    var serializePath: String = "/tmp/s5-netblob.bin"

    mutating func run() async throws {
        var log = SpikeSupport.logger(label: "spike.s5.a")
        log.logLevel = .debug

        let artifacts = URL(fileURLWithPath: artifactsDir, isDirectory: true)
        let imagesDir = artifacts.appendingPathComponent("images", isDirectory: true)
        let rootfsDir  = artifacts.appendingPathComponent("rootfs", isDirectory: true)

        for dir in [imagesDir, rootfsDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        log.info("=== S5-3 Proc-A 開始 ===")

        // ---- S5-3: vmnet C API で network 作成 ----
        log.info("vmnet C API: vmnet_network_configuration_create (VMNET_SHARED_MODE)")

        var configStatus: vmnet_return_t = .VMNET_FAILURE
        guard let config = vmnet_network_configuration_create(.VMNET_SHARED_MODE, &configStatus) else {
            log.error("vmnet_network_configuration_create 失敗: status=\(configStatus)")
            throw ExitCode.failure
        }

        // サブネット 192.168.109.0/24 を指定
        var subnetAddr = in_addr()
        var subnetMask = in_addr()
        withUnsafeMutablePointer(to: &subnetAddr) { ptr in
            _ = inet_aton("192.168.109.0", ptr)
        }
        withUnsafeMutablePointer(to: &subnetMask) { ptr in
            _ = inet_aton("255.255.255.0", ptr)
        }

        let subnetResult = withUnsafePointer(to: subnetAddr) { sa in
            withUnsafePointer(to: subnetMask) { sm in
                vmnet_network_configuration_set_ipv4_subnet(config, sa, sm)
            }
        }
        guard subnetResult == .VMNET_SUCCESS else {
            log.error("vmnet_network_configuration_set_ipv4_subnet 失敗: \(subnetResult)")
            throw ExitCode.failure
        }
        log.info("  サブネット設定完了: 192.168.109.0/24")

        var netStatus: vmnet_return_t = .VMNET_FAILURE
        guard let networkRef = vmnet_network_create(config, &netStatus), netStatus == .VMNET_SUCCESS else {
            log.error("vmnet_network_create 失敗: status=\(netStatus)")
            throw ExitCode.failure
        }
        log.info("  vmnet_network_create 成功")

        // ---- S5-3: serialize ----
        log.info("vmnet_network_copy_serialization 試行")
        var serStatus: vmnet_return_t = .VMNET_FAILURE
        guard let xpcObj = vmnet_network_copy_serialization(networkRef, &serStatus) else {
            log.error("vmnet_network_copy_serialization 失敗: status=\(serStatus)")
            throw ExitCode.failure
        }
        log.info("  serialization 成功")

        // xpc_object_t のバイト列を取り出す
        // vmnet_network_copy_serialization は XPC_TYPE_DICTIONARY を返す。
        // 構造: { "networkSerialization": <data: N bytes> }
        // xpc_dictionary_get_data で "networkSerialization" キーの data を取り出す。
        let blobData: Data
        if xpc_get_type(xpcObj) == XPC_TYPE_DICTIONARY {
            var dataLen: Int = 0
            if let ptr = xpc_dictionary_get_data(xpcObj, "networkSerialization", &dataLen), dataLen > 0 {
                blobData = Data(bytes: ptr, count: dataLen)
                log.info("  xpc_object type=XPC_TYPE_DICTIONARY, networkSerialization=\(dataLen) bytes")
            } else {
                let desc = xpc_copy_description(xpcObj)
                log.error("  XPC_TYPE_DICTIONARY に networkSerialization が無い: \(String(cString: desc))")
                free(UnsafeMutableRawPointer(mutating: desc))
                throw ExitCode.failure
            }
        } else if xpc_get_type(xpcObj) == XPC_TYPE_DATA {
            // 念のため XPC_TYPE_DATA も試みる
            let ptr = xpc_data_get_bytes_ptr(xpcObj)
            let len = xpc_data_get_length(xpcObj)
            if let ptr = ptr, len > 0 {
                blobData = Data(bytes: ptr, count: len)
                log.info("  xpc_object type=XPC_TYPE_DATA, bytes=\(len)")
            } else {
                log.error("  xpc_data bytes が空")
                throw ExitCode.failure
            }
        } else {
            let desc = xpc_copy_description(xpcObj)
            log.error("  xpc_object が予期しない型: \(String(cString: desc))")
            free(UnsafeMutableRawPointer(mutating: desc))
            throw ExitCode.failure
        }

        // blob をファイルに書く
        try blobData.write(to: URL(fileURLWithPath: serializePath))
        log.info("  blob 書き出し完了: \(serializePath) (\(blobData.count) bytes)")

        // ---- NATNetworkInterface で VM-A 起動 ----
        log.info("NATNetworkInterface で VM-A を起動")

        let kernelPath = artifacts.appendingPathComponent("kernel/vmlinux")
        guard FileManager.default.fileExists(atPath: kernelPath.path) else {
            log.error("カーネルが見つからない: \(kernelPath.path)")
            throw ExitCode.failure
        }
        let kernel = Kernel(path: kernelPath, platform: .linuxArm)
        let store  = try ImageStore(path: imagesDir)

        let vminitRef = "ghcr.io/apple/containerization/vminit:0.33.4"
        let initImage = try await store.getInitImage(reference: vminitRef)
        let initfsPath = rootfsDir.appendingPathComponent("s5a-initfs.img")
        try? FileManager.default.removeItem(at: initfsPath)
        let initfsMount = try await initImage.initBlock(at: initfsPath, for: .linuxArm)

        let armPlatform = Platform(arch: "arm64", os: "linux")
        let alpineRef = "docker.io/library/alpine:latest"
        let alpineImage = try await store.pull(reference: alpineRef, platform: armPlatform)
        let alpineRootfsPath = rootfsDir.appendingPathComponent("s5a-rootfs.img")
        try? FileManager.default.removeItem(at: alpineRootfsPath)
        let alpineMount = try await EXT4Unpacker(blockSizeInBytes: 512).unpack(
            alpineImage, for: armPlatform, at: alpineRootfsPath)

        // NATNetworkInterface: DHCP が割り当てた最初の IP が .2 になることを期待。
        // 実際の IP は VM 起動後に ip addr で確認する。
        let vmAStaticCIDR = try CIDRv4("192.168.109.2/24")
        let gatewayAddr = try IPv4Address("192.168.109.1")

        let iface = NATNetworkInterface(
            ipv4Address: vmAStaticCIDR,
            ipv4Gateway: gatewayAddr,
            reference: networkRef
        )

        let vmm = VZVirtualMachineManager(kernel: kernel, initialFilesystem: initfsMount)
        let pod = try LinuxPod("s5-proc-a", vmm: vmm, logger: log) { config in
            config.cpus = 1
            config.memoryInBytes = 256 * 1024 * 1024
            config.hostname = "s5-vm-a"
            config.interfaces = [iface]
        }
        try await pod.addContainer("app", rootfs: alpineMount) { config in
            config.process.arguments = ["sh", "-c", "sleep infinity"]
            config.process.environmentVariables = [
                "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
            ]
        }
        try await pod.create()
        try await pod.startContainer("app")

        // VM 内の実際の IP を確認
        let ipResult = try await runExecInPod(
            pod: pod, containerID: "app",
            args: ["ip", "addr", "show"],
            logger: log
        )
        log.info("VM-A ip addr:\n\(ipResult.stdout)")

        // DHCP 割り当て IP を取り出す (192.168.109.x)
        var vmAActualIP = "192.168.109.2"
        for line in ipResult.stdout.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: CharacterSet.whitespaces)
            if trimmed.hasPrefix("inet 192.168.109.") {
                let parts = trimmed.components(separatedBy: " ")
                if parts.count >= 2 {
                    vmAActualIP = parts[1].components(separatedBy: "/").first ?? vmAActualIP
                }
                break
            }
        }
        log.info("  VM-A 実際の IP: \(vmAActualIP)")

        // FIFO に VM-A IP を書く
        log.info("FIFO に VM-A IP を書き込む: \(fifoPath)")
        let fifoMsg = vmAActualIP + "\n"
        let fifoData = fifoMsg.data(using: .utf8)!
        let fd = Foundation.open(fifoPath, O_WRONLY)
        guard fd >= 0 else {
            log.error("FIFO open 失敗: errno=\(errno)")
            try await pod.stop()
            throw ExitCode.failure
        }
        _ = Foundation.write(fd, [UInt8](fifoData), fifoData.count)
        Foundation.close(fd)
        log.info("  VM-A IP 送信完了")

        // proc-b の完了を待つ
        log.info("proc-b の完了通知待ち: \(doneFifoPath)")
        let dfd = Foundation.open(doneFifoPath, O_RDONLY)
        if dfd >= 0 {
            var buf = [UInt8](repeating: 0, count: 64)
            let n = Foundation.read(dfd, &buf, buf.count)
            Foundation.close(dfd)
            let msg = String(bytes: buf.prefix(max(0, n)), encoding: .utf8) ?? "(empty)"
            log.info("  proc-b 完了: \(msg)")
        }

        log.info("VM-A 停止")
        try await pod.stop()
        // networkRef は ARC で管理される (CF_RETURNS_RETAINED)
        _ = networkRef
        log.info("=== S5-3 Proc-A 完了 ===")
    }
}

// MARK: - exec helper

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
