// spike-s5-proc-b: S5 スパイク プロセス B
//
// 役割 (S5-3):
//   1. proc-a が書いた serialization blob (xpc_object バイト列) をファイルから読む
//   2. xpc_data_create → vmnet_network_create_with_serialization で network ref を復元
//   3. NATNetworkInterface(reference:) で VM-B を起動
//   4. FIFO から VM-A の IP を受け取る
//   5. VM-B から VM-A に ping → S5-3 の判定
//   6. 結果ファイルに書き、done-FIFO で proc-a に通知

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
struct SpikeS5ProcB: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "spike-s5-proc-b",
        abstract: "S5-3 スパイク プロセス B: serialization blob 復元 + NATNetworkInterface + ping 検証"
    )

    @Option(help: "アーティファクトディレクトリ")
    var artifactsDir: String = ".artifacts"

    @Option(help: "VM-A の IP を受け取る FIFO パス")
    var fifoPath: String = "/tmp/s5-fifo"

    @Option(help: "完了通知を proc-a に送る FIFO パス")
    var doneFifoPath: String = "/tmp/s5-done-fifo"

    @Option(help: "proc-a が書いた serialization blob パス")
    var serializePath: String = "/tmp/s5-netblob.bin"

    @Option(help: "結果ファイルパス")
    var resultPath: String = "/tmp/s5-result.txt"

    mutating func run() async throws {
        var log = SpikeSupport.logger(label: "spike.s5.b")
        log.logLevel = .debug

        let artifacts = URL(fileURLWithPath: artifactsDir, isDirectory: true)
        let imagesDir = artifacts.appendingPathComponent("images", isDirectory: true)
        let rootfsDir  = artifacts.appendingPathComponent("rootfs", isDirectory: true)

        for dir in [imagesDir, rootfsDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        log.info("=== S5-3 Proc-B 開始 ===")

        // エラー時でも done-FIFO に通知して proc-a のハングを防ぐ
        nonisolated(unsafe) var doneSent = false
        defer {
            if !doneSent {
                let dfd = Foundation.open(doneFifoPath, O_WRONLY | O_NONBLOCK)
                if dfd >= 0 {
                    let d = "done-or-error\n".data(using: .utf8)!
                    Foundation.write(dfd, [UInt8](d), d.count)
                    Foundation.close(dfd)
                }
            }
        }

        // ---- blob ファイルを待って読む ----
        // proc-a は blob を書き出してから FIFO を open する。
        // proc-b は FIFO より先に blob を待つことで同期を取る。
        log.info("blob ファイル待ち: \(serializePath)")
        var blobWaitMs = 0
        while !FileManager.default.fileExists(atPath: serializePath) {
            if blobWaitMs > 60_000 {
                log.error("blob ファイルが 60 秒待っても来ない")
                throw ExitCode.failure
            }
            try await Task.sleep(nanoseconds: 500_000_000) // 0.5s
            blobWaitMs += 500
        }
        let blobData = try Data(contentsOf: URL(fileURLWithPath: serializePath))
        log.info("  blob 読み込み完了: \(blobData.count) bytes")

        // ---- xpc_object (XPC_TYPE_DICTIONARY) を再構築して vmnet_network_ref を取り出す ----
        // proc-a が書いた blob は { "networkSerialization": <data> } 辞書の data 部分のみ。
        // vmnet_network_create_with_serialization に渡す xpc_object は元の辞書形式が必要。
        log.info("xpc_dictionary_create_empty → vmnet_network_create_with_serialization")
        let networkRef: vmnet_network_ref = try blobData.withUnsafeBytes { rawBuf in
            guard let baseAddr = rawBuf.baseAddress else {
                log.error("blob の baseAddress が nil")
                throw ExitCode.failure
            }
            // XPC_TYPE_DICTIONARY { "networkSerialization": <data> } を再構築
            let xpcDict = xpc_dictionary_create_empty()
            xpc_dictionary_set_data(xpcDict, "networkSerialization", baseAddr, blobData.count)

            var deserStatus: vmnet_return_t = .VMNET_FAILURE
            guard let ref = vmnet_network_create_with_serialization(xpcDict, &deserStatus),
                  deserStatus == .VMNET_SUCCESS else {
                log.error("vmnet_network_create_with_serialization 失敗: status=\(deserStatus)")
                throw ExitCode.failure
            }
            log.info("  vmnet_network_create_with_serialization 成功")
            return ref
        }

        // ---- FIFO から VM-A IP を受け取る ----
        log.info("FIFO から VM-A IP を受け取る: \(fifoPath)")
        let fd = Foundation.open(fifoPath, O_RDONLY)
        guard fd >= 0 else {
            log.error("FIFO open 失敗: errno=\(errno)")
            throw ExitCode.failure
        }
        var buf = [UInt8](repeating: 0, count: 64)
        let n = Foundation.read(fd, &buf, buf.count)
        Foundation.close(fd)
        let vmAIP = String(bytes: buf.prefix(max(0, n)), encoding: .utf8)?
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines) ?? ""
        log.info("  VM-A IP: \(vmAIP)")

        // ---- NATNetworkInterface で VM-B 起動 ----
        log.info("NATNetworkInterface で VM-B を起動")

        let kernelPath = artifacts.appendingPathComponent("kernel/vmlinux")
        guard FileManager.default.fileExists(atPath: kernelPath.path) else {
            log.error("カーネルが見つからない: \(kernelPath.path)")
            throw ExitCode.failure
        }
        let kernel = Kernel(path: kernelPath, platform: .linuxArm)
        let store  = try ImageStore(path: imagesDir)

        let vminitRef = "ghcr.io/apple/containerization/vminit:0.33.4"
        let initImage = try await store.getInitImage(reference: vminitRef)
        let initfsPath = rootfsDir.appendingPathComponent("s5b-initfs.img")
        try? FileManager.default.removeItem(at: initfsPath)
        let initfsMount = try await initImage.initBlock(at: initfsPath, for: .linuxArm)

        let armPlatform = Platform(arch: "arm64", os: "linux")
        let alpineRef = "docker.io/library/alpine:latest"
        let alpineImage = try await store.pull(reference: alpineRef, platform: armPlatform)
        let alpineRootfsPath = rootfsDir.appendingPathComponent("s5b-rootfs.img")
        try? FileManager.default.removeItem(at: alpineRootfsPath)
        let alpineMount = try await EXT4Unpacker(blockSizeInBytes: 512).unpack(
            alpineImage, for: armPlatform, at: alpineRootfsPath)

        // VM-B は .3/24 を使う (proc-a が .2 を取得したため)
        let vmBStaticCIDR = try CIDRv4("192.168.109.3/24")
        let gatewayAddr = try IPv4Address("192.168.109.1")

        let iface = NATNetworkInterface(
            ipv4Address: vmBStaticCIDR,
            ipv4Gateway: gatewayAddr,
            reference: networkRef
        )

        let vmm = VZVirtualMachineManager(kernel: kernel, initialFilesystem: initfsMount)
        let pod = try LinuxPod("s5-proc-b", vmm: vmm, logger: log) { config in
            config.cpus = 1
            config.memoryInBytes = 256 * 1024 * 1024
            config.hostname = "s5-vm-b"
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

        // VM-B の実際の IP を確認
        let ipResult = try await runExecInPod(
            pod: pod, containerID: "app",
            args: ["ip", "addr", "show"],
            logger: log
        )
        log.info("VM-B ip addr:\n\(ipResult.stdout)")

        var vmBActualIP = "192.168.109.3"
        for line in ipResult.stdout.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: CharacterSet.whitespaces)
            if trimmed.hasPrefix("inet 192.168.109.") {
                let parts = trimmed.components(separatedBy: " ")
                if parts.count >= 2 {
                    vmBActualIP = parts[1].components(separatedBy: "/").first ?? vmBActualIP
                }
                break
            }
        }
        log.info("  VM-B 実際の IP: \(vmBActualIP)")

        // ---- ping VM-A from VM-B ----
        log.info("VM-B → VM-A ping 試行: \(vmAIP)")
        let pingResult = try await runExecInPod(
            pod: pod, containerID: "app",
            args: ["ping", "-c", "5", "-W", "2", vmAIP],
            logger: log
        )
        let pingPass = pingResult.exitCode == 0

        let summary = """
        === S5-3 結果 ===
        ネットワーク: 192.168.109.0/24 (C API 直接作成、VMNET_SHARED_MODE)
        blob サイズ: \(blobData.count) bytes
        VM-A IP: \(vmAIP) (proc-a が NATNetworkInterface でブート)
        VM-B IP: \(vmBActualIP) (proc-b が deserialized ref + NATNetworkInterface でブート)
        ping VM-B → VM-A: \(pingPass ? "PASS" : "FAIL") (exit=\(pingResult.exitCode))
        ping stdout:
        \(pingResult.stdout.prefix(400))
        ---
        S5-3 判定: \(pingPass ? "GO — serialization blob でクロスプロセス VmnetNetwork 共有成立" : "FAIL — 別セグメント or 到達不可")
        """

        log.info("\(summary)")
        try summary.data(using: .utf8)?.write(to: URL(fileURLWithPath: resultPath))

        // ---- proc-a に完了通知 ----
        let dfd = Foundation.open(doneFifoPath, O_WRONLY)
        if dfd >= 0 {
            let msg = "done\n"
            let d = msg.data(using: .utf8)!
            Foundation.write(dfd, [UInt8](d), d.count)
            Foundation.close(dfd)
        }
        doneSent = true

        log.info("VM-B 停止")
        try await pod.stop()
        // networkRef は ARC で管理される (CF_RETURNS_RETAINED)
        _ = networkRef
        log.info("=== S5-3 Proc-B 完了 ===")
        print(summary)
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
