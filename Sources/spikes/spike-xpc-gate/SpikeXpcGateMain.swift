// spike-xpc-gate — ADR-0008 必須ゲート実証 (2 独立プロセス版)
//
// 検証シナリオ:
//   1. kanata-netd が launchd Mach service として起動済みであること (make netd-install)
//   2. `orchestrate` サブコマンド: posix_spawn で 2 つの独立クライアントプロセス (boot-vm) を起動
//   3. 各クライアントプロセスが io.kanata.netd に NetdClient() (launchd モード) で接続
//      → blob 受領 → vmnet_network_create_with_serialization → NATNetworkInterface → VM ブート
//   4. クライアントが stdout に "READY:<ip>" を出力
//   5. オーケストレーターが VM-B に ping を指示 → PASS で ADR-0008 ゲート通過
//
// プロセス境界こそが未知数:
//   S5-4 / 旧 spike-xpc-gate は同一プロセス内のみ。
//   このゲートは本番アーキテクチャを忠実に再現し、別プロセスでの deserialize を実証する。
//
// ADR-0008 M2 必須ゲート: 実 XPC (launchd Mach service) 越し → 別プロセス deserialize → VM ping

import ArgumentParser
import Containerization
import ContainerizationExtras
import ContainerizationOCI
import Darwin
import Foundation
import Logging
import NetdXPC
import XPC
import vmnet

// LoggingSystem.bootstrap は一度だけ呼べる — ファイルスコープで初期化
private let _bootstrapOnce: Void = {
    LoggingSystem.bootstrap { label in
        var h = StreamLogHandler.standardError(label: label)
        h.logLevel = .debug
        return h
    }
}()

private func makeLogger(label: String) -> Logger {
    _ = _bootstrapOnce
    return Logger(label: label)
}

@main
@available(macOS 26.0, *)
struct SpikeXpcGate: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "spike-xpc-gate",
        abstract: "ADR-0008 実 XPC ゲート (2 独立プロセス)",
        subcommands: [Orchestrate.self, BootVM.self],
        defaultSubcommand: Orchestrate.self
    )
}

// MARK: - orchestrate サブコマンド

@available(macOS 26.0, *)
struct Orchestrate: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "orchestrate",
        abstract: "kanata-netd (launchd) を前提に 2 クライアントプロセスを起動して VM 間 ping を検証"
    )

    @Option(help: "アーティファクトディレクトリ")
    var artifactsDir: String = ".artifacts"

    @Option(help: "サブネット (x.x.x.0 形式; netd-install の --subnet と一致させること)")
    var subnetStr: String = "192.168.200.0"

    @Option(help: "結果ファイルパス")
    var resultPath: String = "/tmp/xpc-gate-result.txt"

    @Option(help: "自バイナリパス (posix_spawn に渡す)")
    var selfBinary: String = ""

    mutating func run() async throws {
        var log = makeLogger(label: "spike.xpc.gate.orch")
        log.logLevel = .debug

        log.info("=== ADR-0008 実 XPC ゲート開始 (2 独立プロセス) ===")

        let binary = selfBinary.isEmpty
            ? CommandLine.arguments[0]
            : selfBinary

        guard FileManager.default.fileExists(atPath: binary) else {
            log.error("自バイナリが見つからない: \(binary)")
            log.error("  --self-binary でパスを指定してください")
            throw ExitCode.failure
        }

        let parts = subnetStr.components(separatedBy: ".")
        let subnetBase = parts.prefix(3).joined(separator: ".")
        let gatewayIP = "\(subnetBase).1"
        let vmAIP = "\(subnetBase).2"
        let vmBIP = "\(subnetBase).3"

        let artifactsAbs = URL(fileURLWithPath: artifactsDir).standardizedFileURL.path

        // ---- VM-A クライアントプロセス ----
        log.info("=== Phase 1: VM-A クライアントプロセス起動 ===")
        let vmAClient = try SpawnedVM(
            binary: binary,
            args: [
                "boot-vm",
                "--host-ip", vmAIP,
                "--gateway-ip", gatewayIP,
                "--suffix", "a",
                "--artifacts-dir", artifactsAbs,
            ]
        )

        log.info("VM-A プロセス起動 (PID=\(vmAClient.pid)) — READY 待機中...")
        guard let vmAReadyIP = try await vmAClient.waitForReady(timeoutSeconds: 300) else {
            log.error("VM-A が READY を返さなかった (タイムアウト)")
            vmAClient.terminate()
            throw ExitCode.failure
        }
        log.info("VM-A READY: \(vmAReadyIP)")

        // ---- VM-B クライアントプロセス ----
        log.info("=== Phase 2: VM-B クライアントプロセス起動 ===")
        let vmBClient = try SpawnedVM(
            binary: binary,
            args: [
                "boot-vm",
                "--host-ip", vmBIP,
                "--gateway-ip", gatewayIP,
                "--suffix", "b",
                "--artifacts-dir", artifactsAbs,
            ]
        )

        log.info("VM-B プロセス起動 (PID=\(vmBClient.pid)) — READY 待機中...")
        guard let vmBReadyIP = try await vmBClient.waitForReady(timeoutSeconds: 300) else {
            log.error("VM-B が READY を返さなかった (タイムアウト)")
            vmAClient.terminate()
            vmBClient.terminate()
            throw ExitCode.failure
        }
        log.info("VM-B READY: \(vmBReadyIP)")

        // ---- ping: VM-B → VM-A ----
        log.info("=== Phase 3: VM-B → VM-A ping ===")
        log.info("VM-B (PID=\(vmBClient.pid)) に ping 指示: target=\(vmAReadyIP)")
        vmBClient.sendPingCommand(target: vmAReadyIP)

        guard let pingOutput = try await vmBClient.waitForPingResult(timeoutSeconds: 60) else {
            log.error("ping 結果が返らなかった (タイムアウト)")
            vmAClient.terminate()
            vmBClient.terminate()
            throw ExitCode.failure
        }

        vmAClient.terminate()
        vmBClient.terminate()

        let pingPass = pingOutput.contains("bytes from")
            || pingOutput.contains("0% packet loss")
            || pingOutput.contains("5 received")

        // ---- 結果 ----
        let summary = """
        === ADR-0008 実 XPC ゲート結果 ===
        アーキテクチャ: launchd Mach service (io.kanata.netd) + 2 独立クライアントプロセス
        VM-A PID: \(vmAClient.pid)  IP: \(vmAReadyIP)
        VM-B PID: \(vmBClient.pid)  IP: \(vmBReadyIP)
        ping VM-B → VM-A: \(pingPass ? "PASS" : "FAIL")
        ping 出力:
        \(pingOutput.prefix(600))
        ---
        ADR-0008 ゲート判定: \(pingPass ? "PASS — 別プロセス deserialize + L2 共有 + VM 間 ping 成功" : "FAIL")
        """

        log.info("\(summary)")
        try summary.write(to: URL(fileURLWithPath: resultPath), atomically: true, encoding: .utf8)
        print(summary)

        if !pingPass {
            throw ExitCode.failure
        }

        log.info("=== ADR-0008 ゲート完了: PASS ===")
    }
}

// MARK: - boot-vm サブコマンド (クライアントプロセス)

@available(macOS 26.0, *)
struct BootVM: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "boot-vm",
        abstract: "NetdClient (launchd) → blob → VM ブート。READY:<ip> を stdout に出力して stdin 指示を待つ"
    )

    @Option(help: "VM に割り当てる IP")
    var hostIP: String

    @Option(help: "ゲートウェイ IP")
    var gatewayIP: String

    @Option(help: "ブロックデバイス名のサフィックス")
    var suffix: String

    @Option(help: "アーティファクトディレクトリ")
    var artifactsDir: String = ".artifacts"

    mutating func run() async throws {
        var log = makeLogger(label: "spike.xpc.gate.vm.\(suffix)")
        log.logLevel = .debug

        log.info("boot-vm 開始", metadata: [
            "pid": "\(getpid())",
            "host_ip": .string(hostIP),
            "gateway_ip": .string(gatewayIP),
            "suffix": .string(suffix),
        ])

        // netd XPC (launchd Mach service) から blob を取得
        log.info("NetdClient (launchd) 接続中: \(netdServiceName)")
        let client = NetdClient()
        let blobObj = try await client.getNetworkBlob().blob.value
        log.info("blob 取得成功 (type: \(xpc_type_get_name(xpc_get_type(blobObj))))")

        // vmnet_network_ref 復元
        var deserStatus: vmnet_return_t = .VMNET_FAILURE
        guard let vmRef = vmnet_network_create_with_serialization(blobObj, &deserStatus),
              deserStatus == .VMNET_SUCCESS
        else {
            log.error("vmnet_network_create_with_serialization 失敗: \(deserStatus)")
            throw ExitCode.failure
        }
        let refBox = VmnetRefBox(vmRef)
        log.info("vmnet_network_ref 復元成功 (PID=\(getpid()))")

        // VM ブート
        let artifacts = URL(fileURLWithPath: artifactsDir, isDirectory: true)
        let pod = try await bootVM(
            hostIP: hostIP,
            gatewayIP: gatewayIP,
            suffix: suffix,
            refBox: refBox,
            artifactsDir: artifacts,
            logger: log
        )
        defer { Task { try? await pod.stop() } }

        // IP 確定
        let parts = hostIP.components(separatedBy: ".")
        let subnetBase = parts.prefix(3).joined(separator: ".")
        let actualIP = try await getVMIP(
            pod: pod, containerID: "app",
            subnetBase: subnetBase, fallback: hostIP, logger: log
        )
        log.info("VM 起動完了、IP=\(actualIP)")

        // オーケストレーターに通知
        print("READY:\(actualIP)")
        fflush(stdout)

        // stdin からの指示を待つ
        // オーケストレーターが "PING:<target>" を送ってきたら ping を実行
        // stdin が close されたら終了
        log.info("stdin 指示待ち...")
        for try await line in FileHandle.standardInput.bytes.lines {
            let cmd = String(line)
            log.info("stdin 受信: '\(cmd)'")
            if cmd.hasPrefix("PING:") {
                let target = String(cmd.dropFirst(5))
                log.info("ping 実行: \(target)")
                let result = try await runExecInPod(
                    pod: pod, containerID: "app",
                    args: ["ping", "-c", "5", "-W", "2", target],
                    logger: log
                )
                print("PING_RESULT:\(result.exitCode):\(result.stdout.replacingOccurrences(of: "\n", with: "\\n"))")
                fflush(stdout)
            } else if cmd == "QUIT" {
                break
            }
        }

        log.info("boot-vm 終了")
        _ = blobObj
        _ = refBox
    }
}

// MARK: - SpawnedVM (posix_spawn wrapper)

@available(macOS 26.0, *)
final class SpawnedVM: @unchecked Sendable {
    let pid: pid_t
    private let stdoutPipe: Pipe
    private let stdinPipe: Pipe
    private var readyIP: String?
    private var pingResult: String?
    private let lock = NSLock()

    init(binary: String, args: [String]) throws {
        let stdoutPipe = Pipe()
        let stdinPipe = Pipe()
        self.stdoutPipe = stdoutPipe
        self.stdinPipe = stdinPipe

        var pid: pid_t = 0
        let allArgs = [binary] + args
        let cArgs = allArgs.map { strdup($0) } + [nil]
        defer { cArgs.forEach { free($0) } }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        // stdout → stdoutPipe.fileHandleForWriting
        posix_spawn_file_actions_adddup2(&fileActions, stdoutPipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        // stdin ← stdinPipe.fileHandleForReading
        posix_spawn_file_actions_adddup2(&fileActions, stdinPipe.fileHandleForReading.fileDescriptor, STDIN_FILENO)
        // stderr は継承 (ログが見えるようにする)
        posix_spawn_file_actions_adddup2(&fileActions, STDERR_FILENO, STDERR_FILENO)

        // 子プロセスが使わないパイプ端を閉じる
        posix_spawn_file_actions_addclose(&fileActions, stdoutPipe.fileHandleForReading.fileDescriptor)
        posix_spawn_file_actions_addclose(&fileActions, stdinPipe.fileHandleForWriting.fileDescriptor)

        let ret = posix_spawn(&pid, binary, &fileActions, nil, cArgs.map { $0 }, nil)
        guard ret == 0 else {
            throw SpawnError("posix_spawn failed: \(String(cString: strerror(ret)))")
        }
        self.pid = pid

        // 子プロセス側のパイプ端を親で閉じる
        try? stdoutPipe.fileHandleForWriting.close()
        try? stdinPipe.fileHandleForReading.close()
    }

    /// stdout を非同期で読み、"READY:<ip>" が来るまで待つ
    func waitForReady(timeoutSeconds: Int) async throws -> String? {
        return try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask {
                for try await line in self.stdoutPipe.fileHandleForReading.bytes.lines {
                    if line.hasPrefix("READY:") {
                        let ip = String(line.dropFirst(6))
                        self.lock.withLock { self.readyIP = ip }
                        return ip
                    }
                    if line.hasPrefix("PING_RESULT:") {
                        self.lock.withLock { self.pingResult = String(line.dropFirst(12)) }
                    }
                }
                return nil
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds) * 1_000_000_000)
                return nil
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    /// "PING:<target>" コマンドを stdin に送る
    func sendPingCommand(target: String) {
        let cmd = "PING:\(target)\n"
        try? stdinPipe.fileHandleForWriting.write(contentsOf: Data(cmd.utf8))
    }

    /// stdout から "PING_RESULT:..." が来るまで待つ
    func waitForPingResult(timeoutSeconds: Int) async throws -> String? {
        // すでに受信済みの場合
        if let r = lock.withLock({ pingResult }) { return r }

        return try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask {
                for try await line in self.stdoutPipe.fileHandleForReading.bytes.lines {
                    if line.hasPrefix("PING_RESULT:") {
                        let r = String(line.dropFirst(12))
                        self.lock.withLock { self.pingResult = r }
                        return r
                    }
                }
                return nil
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds) * 1_000_000_000)
                return nil
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    func terminate() {
        kill(pid, SIGTERM)
        try? stdinPipe.fileHandleForWriting.close()
    }
}

struct SpawnError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { self.description = d }
}

// MARK: - vmnet ユーティリティ

@available(macOS 26.0, *)
private func bootVM(
    hostIP: String,
    gatewayIP: String,
    suffix: String,
    refBox: VmnetRefBox,
    artifactsDir: URL,
    logger: Logger
) async throws -> LinuxPod {
    let imagesDir = artifactsDir.appendingPathComponent("images", isDirectory: true)
    let rootfsDir = artifactsDir.appendingPathComponent("rootfs", isDirectory: true)
    for dir in [imagesDir, rootfsDir] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    let kernelPath = artifactsDir.appendingPathComponent("kernel/vmlinux")
    guard FileManager.default.fileExists(atPath: kernelPath.path) else {
        logger.error("カーネルが見つからない: \(kernelPath.path)")
        throw ExitCode.failure
    }
    let kernel = Kernel(path: kernelPath, platform: .linuxArm)
    let store = try ImageStore(path: imagesDir)

    let vminitRef = "ghcr.io/apple/containerization/vminit:0.33.4"
    let initImage = try await store.getInitImage(reference: vminitRef)
    let armPlatform = Platform(arch: "arm64", os: "linux")
    let alpineRef = "docker.io/library/alpine:latest"
    let alpineImage = try await store.pull(reference: alpineRef, platform: armPlatform)

    let initfsPath = rootfsDir.appendingPathComponent("xpc-gate2-initfs-\(suffix).img")
    let rootfsPath = rootfsDir.appendingPathComponent("xpc-gate2-rootfs-\(suffix).img")
    try? FileManager.default.removeItem(at: initfsPath)
    try? FileManager.default.removeItem(at: rootfsPath)

    let initfsMount = try await initImage.initBlock(at: initfsPath, for: .linuxArm)
    let rootfsMount = try await EXT4Unpacker(blockSizeInBytes: 512).unpack(
        alpineImage, for: armPlatform, at: rootfsPath)

    let iface = NATNetworkInterface(
        ipv4Address: try CIDRv4("\(hostIP)/24"),
        ipv4Gateway: try IPv4Address(gatewayIP),
        reference: refBox.ref
    )

    let vmName = "xpc-gate2-\(suffix)-\(getpid())"
    let vmm = VZVirtualMachineManager(kernel: kernel, initialFilesystem: initfsMount)
    let pod = try LinuxPod(vmName, vmm: vmm, logger: logger) { config in
        config.cpus = 1
        config.memoryInBytes = 256 * 1024 * 1024
        config.hostname = vmName
        config.interfaces = [iface]
    }
    try await pod.addContainer("app", rootfs: rootfsMount) { config in
        config.process.arguments = ["sh", "-c", "sleep infinity"]
        config.process.environmentVariables = [
            "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        ]
    }
    try await pod.create()
    try await pod.startContainer("app")
    logger.info("VM ブート完了 (PID=\(getpid()))")
    return pod
}

// MARK: - VmnetRefBox

final class VmnetRefBox: @unchecked Sendable {
    nonisolated(unsafe) let ref: vmnet_network_ref
    init(_ ref: vmnet_network_ref) { self.ref = ref }
}

// MARK: - IP 取得・exec ユーティリティ

@available(macOS 26.0, *)
private func getVMIP(pod: LinuxPod, containerID: String, subnetBase: String, fallback: String, logger: Logger) async throws -> String {
    let result = try await runExecInPod(pod: pod, containerID: containerID,
        args: ["ip", "addr", "show"], logger: logger)
    logger.debug("ip addr:\n\(result.stdout)")
    return extractIP(from: result.stdout, prefix: "\(subnetBase).") ?? fallback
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
