// spike-s1-pod: LinuxPod で 1 VM 複数コンテナ検証スパイク (S1)
//
// NOTE: ビルドには Xcode 26 / Swift 6.2 が必要。
//       コードは containerization 0.33.4 の実際のシグネチャに合わせて書いている。
//
// 使い方:
//   make build && .build/debug/spike-s1-pod
//   オプション: --artifacts-dir .artifacts --phase 1|2|all

import ArgumentParser
import Containerization
import ContainerizationOCI
import Foundation
import Logging
import SpikeSupport

// MARK: - Entry point

@main
@available(macOS 10.15, macCatalyst 13, iOS 13, tvOS 13, watchOS 6, *)
struct SpikeS1Pod: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "spike-s1-pod",
        abstract: "S1 スパイク: LinuxPod で 1 VM に nginx + sidecar の 2 コンテナを立ち上げ動作を検証する。"
    )

    @Option(help: "アーティファクトのルートディレクトリ")
    var artifactsDir: String = ".artifacts"

    @Option(help: "実行フェーズ: 1=コンテナ検証のみ / 2=vmnet+curl / all=両方")
    var phase: String = "all"

    mutating func run() async throws {
        var log = SpikeSupport.logger(label: "spike.s1")
        log.logLevel = .debug

        let artifacts = URL(fileURLWithPath: artifactsDir, isDirectory: true)
        let imagesDir = artifacts.appendingPathComponent("images",  isDirectory: true)
        let rootfsDir  = artifacts.appendingPathComponent("rootfs", isDirectory: true)
        let logsDir    = artifacts.appendingPathComponent("logs",   isDirectory: true)

        for dir in [imagesDir, rootfsDir, logsDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        var measurements = MeasurementTable()

        // ------------------------------------------------------------------
        // 1. ツール準備: ImageStore / Kernel
        // ------------------------------------------------------------------
        log.info("=== Step 1: ImageStore / Kernel ===")

        let store = try ImageStore(path: imagesDir)

        let kernelPath = artifacts.appendingPathComponent("kernel/vmlinux")
        guard FileManager.default.fileExists(atPath: kernelPath.path) else {
            log.error("カーネルが見つからない: \(kernelPath.path) — make fetch-kernel を実行してください")
            throw ExitCode.failure
        }
        let kernel = Kernel(path: kernelPath, platform: .linuxArm)

        // ------------------------------------------------------------------
        // 2. vminit イメージ pull → initfs 作成
        // ------------------------------------------------------------------
        log.info("=== Step 2: vminit pull & initfs 作成 ===")
        let vminitRef = "ghcr.io/apple/containerization/vminit:0.33.4"
        log.info("pull: \(vminitRef)")

        let (initImage, pullInitM) = try await Measurement.measure("vminit pull") {
            try await store.getInitImage(reference: vminitRef)
        }
        measurements.add(pullInitM)

        let initfsPath = rootfsDir.appendingPathComponent("initfs.img")
        let (initfsMount, initfsM) = try await Measurement.measure("initfs 作成") {
            try await initImage.initBlock(at: initfsPath, for: .linuxArm)
        }
        measurements.add(initfsM)

        // ------------------------------------------------------------------
        // 3. コンテナイメージ pull → EXT4 rootfs 化
        // ------------------------------------------------------------------
        log.info("=== Step 3: nginx:alpine & alpine:3.21 pull & EXT4 unpack ===")

        let armPlatform = Platform(arch: "arm64", os: "linux")

        // nginx:alpine
        let nginxRef = "docker.io/library/nginx:alpine"
        log.info("pull: \(nginxRef)")
        let (nginxImage, pullNginxM) = try await Measurement.measure("nginx pull") {
            try await store.pull(reference: nginxRef, platform: armPlatform)
        }
        measurements.add(pullNginxM)

        let nginxRootfsPath = rootfsDir.appendingPathComponent("nginx-rootfs.img")
        let (nginxMount, unpackNginxM) = try await Measurement.measure("nginx EXT4 unpack") {
            try await EXT4Unpacker(blockSizeInBytes: 512).unpack(nginxImage, for: armPlatform, at: nginxRootfsPath)
        }
        measurements.add(unpackNginxM)

        // alpine:3.21
        let alpineRef = "docker.io/library/alpine:3.21"
        log.info("pull: \(alpineRef)")
        let (alpineImage, pullAlpineM) = try await Measurement.measure("alpine pull") {
            try await store.pull(reference: alpineRef, platform: armPlatform)
        }
        measurements.add(pullAlpineM)

        let alpineRootfsPath = rootfsDir.appendingPathComponent("alpine-rootfs.img")
        let (alpineMount, unpackAlpineM) = try await Measurement.measure("alpine EXT4 unpack") {
            try await EXT4Unpacker(blockSizeInBytes: 512).unpack(alpineImage, for: armPlatform, at: alpineRootfsPath)
        }
        measurements.add(unpackAlpineM)

        // ------------------------------------------------------------------
        // 4. LinuxPod 構築
        // ------------------------------------------------------------------
        log.info("=== Step 4: LinuxPod 構築 (phase: \(phase)) ===")

        var network: VmnetNetwork? = nil
        var vmInterface: (any Interface)? = nil

        if phase == "2" || phase == "all" {
            log.info("Phase 2: VmnetNetwork を作成")
            do {
                var net = try VmnetNetwork()
                vmInterface = try net.createInterface("eth0")
                network = net
                log.info("vmnet サブネット: \(net.subnet)")
            } catch {
                log.warning("VmnetNetwork 作成失敗(entitlement 不足の可能性): \(error)")
                log.warning("  -> Phase 1 のみ継続")
            }
        }

        let vmm = VZVirtualMachineManager(
            kernel: kernel,
            initialFilesystem: initfsMount
        )

        let interfaces: [any Interface] = vmInterface.map { [$0] } ?? []

        let pod = try LinuxPod("s1-spike-pod", vmm: vmm, logger: log) { config in
            config.cpus = 1
            config.memoryInBytes = 512 * 1024 * 1024
            config.shareProcessNamespace = true
            config.hostname = "s1-spike"
            config.interfaces = interfaces
        }

        // create() 前に全コンテナを登録(HotplugProvider 未実装のため後から addContainer 不可)
        log.info("web(nginx)コンテナを登録")
        try await pod.addContainer("web", rootfs: nginxMount) { config in
            config.cpus = 1
            config.memoryInBytes = 128 * 1024 * 1024
            config.process.arguments = ["nginx", "-g", "daemon off;"]
            config.process.environmentVariables = [
                "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
            ]
        }

        log.info("sidecar(alpine)コンテナを登録")
        try await pod.addContainer("sidecar", rootfs: alpineMount) { config in
            config.cpus = 1
            config.memoryInBytes = 64 * 1024 * 1024
            config.process.arguments = ["sh", "-c", "sleep infinity"]
            config.process.environmentVariables = [
                "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
            ]
        }

        // ------------------------------------------------------------------
        // 5. VM ブート & コンテナ起動
        // ------------------------------------------------------------------
        log.info("=== Step 5: VM ブート & コンテナ起動 ===")

        let createM = try await Measurement.measure("create (VM boot)") {
            try await pod.create()
        }
        measurements.add(createM)
        log.info("VM ブート完了: \(String(format: "%.0f", createM.elapsedMs)) ms")

        let startWebM = try await Measurement.measure("startContainer(web)") {
            try await pod.startContainer("web")
        }
        measurements.add(startWebM)

        let startSidecarM = try await Measurement.measure("startContainer(sidecar)") {
            try await pod.startContainer("sidecar")
        }
        measurements.add(startSidecarM)

        // nginx が listen するまで少し待つ
        try await Task.sleep(nanoseconds: 2_000_000_000)

        // ------------------------------------------------------------------
        // 6. exec 検証: net ns / PID ns / cgroup
        // ------------------------------------------------------------------
        log.info("=== Step 6: exec 検証 ===")
        var pass = true

        // 6a. net ns 共有: sidecar から wget http://127.0.0.1
        log.info("  6a. net ns 共有 — sidecar から wget http://127.0.0.1")
        let wgetResult = try await runExecAndCapture(
            pod: pod, containerID: "sidecar",
            args: ["wget", "-q", "-O", "-", "http://127.0.0.1"],
            logger: log
        )
        let netNsOK = wgetResult.exitCode == 0
        log.info("  exit=\(wgetResult.exitCode), stdout(先頭80): \(wgetResult.stdout.prefix(80))")
        log.info("  -> net ns 共有: \(netNsOK ? "PASS" : "FAIL")")
        if !netNsOK { pass = false }

        // 6b. PID ns 共有: sidecar から ps aux に nginx が見えるか
        log.info("  6b. PID ns 共有 — sidecar から ps aux")
        let psResult = try await runExecAndCapture(
            pod: pod, containerID: "sidecar",
            args: ["ps", "aux"],
            logger: log
        )
        let pidNsOK = psResult.exitCode == 0 && psResult.stdout.contains("nginx")
        log.info("  exit=\(psResult.exitCode), stdout: \(psResult.stdout.prefix(300))")
        log.info("  -> PID ns 共有: \(pidNsOK ? "PASS" : "FAIL")")
        if !pidNsOK { pass = false }

        // 6c. cgroup 制限確認(v2 / v1 両対応)
        log.info("  6c. cgroup 制限確認")
        let cgroupV2Result = try await runExecAndCapture(
            pod: pod, containerID: "sidecar",
            args: ["cat", "/sys/fs/cgroup/memory.max"],
            logger: log
        )
        let cgroupOK: Bool
        if cgroupV2Result.exitCode == 0 {
            log.info("  cgroup v2: memory.max=\(cgroupV2Result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))")
            cgroupOK = true
        } else {
            let cgroupV1Result = try await runExecAndCapture(
                pod: pod, containerID: "sidecar",
                args: ["cat", "/sys/fs/cgroup/memory/memory.limit_in_bytes"],
                logger: log
            )
            cgroupOK = cgroupV1Result.exitCode == 0
            log.info("  cgroup v1: exit=\(cgroupV1Result.exitCode), val=\(cgroupV1Result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        log.info("  -> cgroup 制限: \(cgroupOK ? "PASS" : "WARN(未確認)")")

        // ------------------------------------------------------------------
        // 7. 最重要未知数: stopContainer → startContainer 再起動
        // ------------------------------------------------------------------
        log.info("=== Step 7: コンテナ再起動検証 (最重要未知数) ===")
        var restartOK = false
        do {
            log.info("  sidecar を stopContainer...")
            try await pod.stopContainer("sidecar")
            log.info("  stopContainer 成功")

            try await Task.sleep(nanoseconds: 500_000_000)

            log.info("  sidecar を startContainer (再起動)...")
            let restartM = try await Measurement.measure("再起動 startContainer(sidecar)") {
                try await pod.startContainer("sidecar")
            }
            measurements.add(restartM)

            try await Task.sleep(nanoseconds: 500_000_000)

            let echoResult = try await runExecAndCapture(
                pod: pod, containerID: "sidecar",
                args: ["echo", "restart-ok"],
                logger: log
            )
            restartOK = echoResult.exitCode == 0 && echoResult.stdout.contains("restart-ok")
            log.info("  再起動後 exec: exit=\(echoResult.exitCode), stdout=\(echoResult.stdout)")
        } catch {
            log.error("  stopContainer/startContainer 例外: \(error)")
            log.warning("""
              -> 再起動 FAIL。K8s restartPolicy の代替案が必要:
                 (a) VM ごと再起動(全コンテナ巻き添え、簡単だが副作用大)
                 (b) vminitd gRPC の CreateProcess を直接叩く — ADR-0006 草案参照
              """)
        }
        log.info("  -> コンテナ再起動: \(restartOK ? "PASS" : "FAIL")")
        if !restartOK { pass = false }

        // ------------------------------------------------------------------
        // 8. stdout ログ保存(M4 logs の基礎実験)
        // ------------------------------------------------------------------
        log.info("=== Step 8: stdout ログ保存 ===")
        let nginxLogPath = logsDir.appendingPathComponent("nginx-stdout.log")
        do {
            let logWriter = try FileWriter(url: nginxLogPath)
            let versionResult = try await runExecAndCapture(
                pod: pod, containerID: "web",
                args: ["nginx", "-v"],
                logger: log
            )
            let combined = versionResult.stdout + versionResult.stderr
            try logWriter.write(combined.data(using: .utf8) ?? Data())
            try logWriter.close()
            log.info("  保存: \(nginxLogPath.path)")
        } catch {
            log.warning("  ログ保存失敗: \(error)")
        }

        // ------------------------------------------------------------------
        // 9. Phase 2: VmnetNetwork — Mac から curl
        // ------------------------------------------------------------------
        if (phase == "2" || phase == "all"), let iface = vmInterface {
            log.info("=== Step 9: Phase 2 — Mac 側から curl ===")
            // ipv4Address は CIDRv4 型。.address プロパティが IPv4Address でその description が "x.x.x.x"
            let vmIP = iface.ipv4Address.address.description
            log.info("  VM IP: \(vmIP)")

            let curlProc = Process()
            curlProc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            curlProc.arguments = ["-sf", "--max-time", "5", "http://\(vmIP)"]
            let curlPipe = Pipe()
            curlProc.standardOutput = curlPipe
            curlProc.standardError  = curlPipe
            try curlProc.run()
            curlProc.waitUntilExit()
            let curlOut = String(
                data: curlPipe.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            ) ?? ""

            if curlProc.terminationStatus == 0 {
                log.info("  [PASS] Phase 2 curl 成功: \(curlOut.prefix(80))")
                log.info("  -> entitlement のみで vmnet が動くことを確認")
            } else {
                log.error("  [FAIL] Phase 2 curl 失敗: exit=\(curlProc.terminationStatus)")
                log.error("         出力: \(curlOut.prefix(200))")
                log.warning("  -> root 実行や追加 entitlement が必要な可能性あり")
            }
        }

        // ------------------------------------------------------------------
        // 後始末 & サマリー
        // ------------------------------------------------------------------
        log.info("=== Pod stop ===")
        try await pod.stop()

        measurements.print()

        print("""

        === S1 スパイク 結果サマリー ===
        net ns 共有:        \(netNsOK   ? "PASS" : "FAIL")
        PID ns 共有:        \(pidNsOK   ? "PASS" : "FAIL")
        cgroup 確認:        \(cgroupOK  ? "PASS" : "WARN")
        コンテナ再起動:     \(restartOK ? "PASS" : "FAIL")
        ================================
        """)

        print(pass
            ? "[GO]    S1 全検証通過 — LinuxPod は K8s Pod モデルの実装基盤として成立"
            : "[NO-GO] 一部検証失敗 — docs/spikes/01-linuxpod.md の代替案を参照"
        )

        // suppress unused variable warning for network (holds the vmnet alive)
        _ = network
    }
}

// MARK: - exec ヘルパ

struct ExecResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

// スパイク用スレッドセーフデータアキュムレータ
final class DataAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var _data = Data()
    func append(_ d: Data) { lock.lock(); defer { lock.unlock() }; _data.append(d) }
    var data: Data { lock.lock(); defer { lock.unlock() }; return _data }
}

func runExecAndCapture(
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
        config.environmentVariables = [
            "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        ]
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

// MARK: - ClosureWriter (Writer プロトコル実装)

final class ClosureWriter: Writer, @unchecked Sendable {
    private let handler: @Sendable (Data) -> Void
    private let closeLock = NSLock()
    private var closed = false

    init(_ handler: @Sendable @escaping (Data) -> Void) {
        self.handler = handler
    }

    func write(_ data: Data) throws {
        closeLock.lock(); defer { closeLock.unlock() }
        guard !closed else { return }
        handler(data)
    }

    func close() throws {
        closeLock.lock(); defer { closeLock.unlock() }
        closed = true
    }
}
