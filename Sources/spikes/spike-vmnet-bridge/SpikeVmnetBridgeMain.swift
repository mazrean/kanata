// spike-vmnet-bridge: vmnet + VZ で host bridge inet 出現と host→VM 到達を隔離検証
//
// 目的:
//   kanata の control plane 全体を排し、
//   「VM が VZVmnetNetworkDeviceAttachment で vmnet に attach したとき、
//    macOS host 側に当該サブネットの inet を持つ bridge が出るか」を最小構成で確認する。
//
// 検証方針:
//   1. VmnetNetwork(Containerization)でネットワーク作成
//      - CIDRv4 に "x.x.x.0/24"(ネットワークアドレス)を渡す
//        → configureSubnetV4 が内部で .gateway (.1) を set_ipv4_subnet へ渡す
//   2. 最小 Linux VM を LinuxPod で 1 個起動
//   3. VM 起動後 5 秒ごとに getifaddrs で bridge*/vmenet* の inet を出力
//   4. 要求サブネットの inet が出現したら [FOUND] をログ
//   5. host→VM (.2 = vmnet 割り当て) へ TCP connect を試みる
//   6. observeSec 秒計測後に VM を停止してクリーンアップ
//
// ビルド & 実行:
//   swift build --build-path /tmp/kanata-build --product spike-vmnet-bridge
//   codesign --force --sign - --entitlements signing/vm.entitlements \
//     /tmp/kanata-build/arm64-apple-macosx/debug/spike-vmnet-bridge
//   /tmp/kanata-build/arm64-apple-macosx/debug/spike-vmnet-bridge \
//     --artifacts-dir .artifacts --subnet 192.168.123.0

import ArgumentParser
import Containerization
import ContainerizationExtras
import ContainerizationOCI
import Foundation
import Logging
import Network
import SpikeSupport

@main
@available(macOS 26.0, *)
struct SpikeVmnetBridge: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "spike-vmnet-bridge",
        abstract: "最小 vmnet+VZ spike: host bridge inet 出現 + host→VM 到達を隔離検証"
    )

    @Option(help: "アーティファクトのルートディレクトリ")
    var artifactsDir: String = ".artifacts"

    @Option(help: "hint サブネット (x.x.x.0 形式, /24 固定)")
    var subnet: String = "192.168.123.0"

    @Option(help: "観測時間(秒)")
    var observeSec: Int = 30

    mutating func run() async throws {
        var log = SpikeSupport.logger(label: "spike.vmnet-bridge")
        log.logLevel = .debug

        let artifacts = URL(fileURLWithPath: artifactsDir, isDirectory: true)
        let kernelPath = artifacts.appendingPathComponent("kernel/vmlinux")
        let rootfsDir  = artifacts.appendingPathComponent("rootfs", isDirectory: true)
        let imagesDir  = artifacts.appendingPathComponent("images",  isDirectory: true)

        guard FileManager.default.fileExists(atPath: kernelPath.path) else {
            log.error("カーネルが見つからない: \(kernelPath.path) — make fetch-kernel を実行してください")
            throw ExitCode.failure
        }

        for dir in [rootfsDir, imagesDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // ---------------------------------------------------------------
        // Step 1: VmnetNetwork 作成
        // ---------------------------------------------------------------
        log.info("=== Step 1: VmnetNetwork 作成 ===")
        log.info("hint subnet=\(subnet)/24")

        // CIDRv4 にはネットワークアドレス (.0) を渡す。
        // VmnetNetwork.configureSubnetV4 が内部で .gateway (.1) に変換して set_ipv4_subnet へ渡す。
        let cidr = try CIDRv4("\(subnet)/24")
        log.info("VmnetNetwork(subnet: \(cidr)) 作成中...")

        var network = try VmnetNetwork(subnet: cidr)
        let actualSubnet = network.subnet
        log.info("[vmnet] 割り当てサブネット: \(actualSubnet)")

        // createInterface はアドレス (.2 など) を割り当てる
        guard let vmInterface = try network.createInterface("vm0") else {
            log.error("[vmnet] createInterface が nil を返した — アドレスプール枯渇?")
            throw ExitCode.failure
        }
        let vmIP = vmInterface.ipv4Address.address.description
        let vmGateway = vmInterface.ipv4Gateway?.description ?? "(nil)"
        log.info("[vmnet] VM IP=\(vmIP) gateway=\(vmGateway)")

        // ---------------------------------------------------------------
        // Step 2: vminit イメージ & rootfs 準備
        // ---------------------------------------------------------------
        log.info("=== Step 2: vminit & rootfs 準備 ===")

        let store = try ImageStore(path: imagesDir)
        let vminitRef = "ghcr.io/apple/containerization/vminit:0.33.4"
        log.info("pull vminit: \(vminitRef)")
        let initImage = try await store.getInitImage(reference: vminitRef)

        let initfsPath = rootfsDir.appendingPathComponent("vmnet-bridge-initfs.img")
        let (initfsMount, _) = try await Measurement.measure("initfs 作成") {
            try await initImage.initBlock(at: initfsPath, for: .linuxArm)
        }

        let alpineRef = "docker.io/library/alpine:3.21"
        log.info("pull alpine: \(alpineRef)")
        let armPlatform = Platform(arch: "arm64", os: "linux")
        let alpineImage = try await store.pull(reference: alpineRef, platform: armPlatform)
        let alpineRootfsPath = rootfsDir.appendingPathComponent("vmnet-bridge-alpine.img")
        let (alpineMount, _) = try await Measurement.measure("alpine EXT4 unpack") {
            try await EXT4Unpacker(blockSizeInBytes: 512).unpack(alpineImage, for: armPlatform, at: alpineRootfsPath)
        }

        // ---------------------------------------------------------------
        // Step 3: LinuxPod で VM 起動
        // ---------------------------------------------------------------
        log.info("=== Step 3: VM 起動 ===")

        let kernel = Kernel(path: kernelPath, platform: .linuxArm)
        let vmm = VZVirtualMachineManager(
            kernel: kernel,
            initialFilesystem: initfsMount
        )

        let pod = try LinuxPod("spike-vmnet-bridge-pod", vmm: vmm, logger: log) { config in
            config.cpus = 1
            config.memoryInBytes = 256 * 1024 * 1024
            config.hostname = "spike-bridge"
            config.interfaces = [vmInterface as any Interface]
        }

        // probe コンテナ: ip addr を出力してから nc で 7777 番を listen、その後 sleep infinity
        try await pod.addContainer("probe", rootfs: alpineMount) { config in
            config.cpus = 1
            config.memoryInBytes = 64 * 1024 * 1024
            config.process.arguments = [
                "sh", "-c",
                "ip addr show; ip route show; nc -lk -p 7777 &>/dev/null & sleep infinity"
            ]
            config.process.environmentVariables = [
                "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
            ]
        }

        log.info("VM ブート中...")
        let bootStart = Date()
        try await pod.create()
        let bootElapsed = Date().timeIntervalSince(bootStart)
        log.info("[VM] ブート完了: \(String(format: "%.1f", bootElapsed))s")

        try await pod.startContainer("probe")
        log.info("[VM] probe コンテナ起動完了")

        // ---------------------------------------------------------------
        // Step 4: host bridge inet 観測 & host→VM TCP 試行
        // ---------------------------------------------------------------
        log.info("=== Step 4: host bridge inet 観測 (観測時間: \(observeSec)s) ===")
        log.info("探索サブネット prefix: \(targetPrefix(subnet))")
        log.info("VM IP (TCP 試行先): \(vmIP):7777")

        var bridgeFound = false
        var tcpReachable = false
        let observeEnd = Date().addingTimeInterval(Double(observeSec))

        while Date() < observeEnd {
            // getifaddrs で全 inet を列挙
            let ifaces = listInetAddresses()

            // bridge*/vmenet* および要求サブネットのアドレスを持つ IF を報告
            let bridgeCandidates = ifaces.filter {
                $0.name.hasPrefix("bridge") || $0.name.hasPrefix("vmenet")
            }
            let targetCandidates = ifaces.filter {
                $0.addr.hasPrefix(targetPrefix(subnet))
            }

            if !bridgeCandidates.isEmpty {
                log.info("[ifaddrs bridge/vmenet]")
                for c in bridgeCandidates { log.info("  \(c.name): \(c.addr)") }
            }
            if !targetCandidates.isEmpty {
                log.info("[ifaddrs \(targetPrefix(subnet))*]")
                for c in targetCandidates { log.info("  \(c.name): \(c.addr)") }
                if !bridgeFound {
                    let elapsed = Date().timeIntervalSince(bootStart)
                    log.info("[FOUND] host に \(targetPrefix(subnet))* の inet 出現 — 経過: \(String(format: "%.1f", elapsed))s 後")
                    bridgeFound = true
                }
            } else {
                log.debug("[ifaddrs] \(targetPrefix(subnet))* の inet はまだなし")
            }

            // host→VM TCP 試行
            if !tcpReachable {
                tcpReachable = await tryTCPConnect(host: vmIP, port: 7777, timeoutSec: 2)
                if tcpReachable {
                    let elapsed = Date().timeIntervalSince(bootStart)
                    log.info("[TCP] host→\(vmIP):7777 到達 — 経過: \(String(format: "%.1f", elapsed))s 後")
                } else {
                    log.debug("[TCP] host→\(vmIP):7777 まだ届かず")
                }
            }

            try await Task.sleep(nanoseconds: 5_000_000_000)
        }

        // ---------------------------------------------------------------
        // Step 5: VM 内 ip addr 確認 (exec)
        // ---------------------------------------------------------------
        log.info("=== Step 5: VM 内 ip addr 確認 ===")
        do {
            let result = try await runExecCapture(pod: pod, containerID: "probe",
                                                  args: ["ip", "addr"], logger: log)
            log.info("[VM ip addr]\n\(result.stdout)")
        } catch {
            log.warning("[VM ip addr] exec 失敗: \(error)")
        }

        // ---------------------------------------------------------------
        // 後始末
        // ---------------------------------------------------------------
        log.info("=== 後始末: Pod 停止 ===")
        try await pod.stop()
        _ = network  // vmnet ネットワークの生存を保証

        // ---------------------------------------------------------------
        // サマリー
        // ---------------------------------------------------------------
        print("""

        === spike-vmnet-bridge 結果サマリー ===
        hint subnet:      \(subnet)/24
        vmnet 実 subnet:  \(actualSubnet)
        VM IP:            \(vmIP)
        host bridge inet: \(bridgeFound ? "YES (出現)" : "NO (出現せず)")
        host→VM TCP:      \(tcpReachable ? "REACH" : "UNREACHABLE")
        ========================================
        """)
    }
}

// MARK: - ユーティリティ

/// 探索する IP プレフィックス ("x.x.x." 形式)。
private func targetPrefix(_ subnet: String) -> String {
    let octets = subnet.components(separatedBy: ".")
    guard octets.count >= 3 else { return subnet }
    return "\(octets[0]).\(octets[1]).\(octets[2])."
}

// MARK: - getifaddrs ラッパー

private struct InetRecord { let name: String; let addr: String }

private func listInetAddresses() -> [InetRecord] {
    var result: [InetRecord] = []
    var ifap: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifap) == 0, let ifa0 = ifap else { return result }
    defer { freeifaddrs(ifa0) }

    var ifa: UnsafeMutablePointer<ifaddrs>? = ifa0
    while let cur = ifa {
        defer { ifa = cur.pointee.ifa_next }
        guard let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
        let name = String(cString: cur.pointee.ifa_name)
        var buf = [UInt8](repeating: 0, count: Int(INET_ADDRSTRLEN))
        sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
            var addr = sin.pointee.sin_addr
            inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN))
        }
        let end = buf.firstIndex(of: 0) ?? buf.endIndex
        let addr = String(decoding: buf[..<end], as: UTF8.self)
        result.append(InetRecord(name: name, addr: addr))
    }
    return result
}

// MARK: - TCP 疎通確認

private func tryTCPConnect(host: String, port: UInt16, timeoutSec: Int) async -> Bool {
    return await withCheckedContinuation { cont in
        let conn = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port)!,
            using: .tcp
        )
        // 同一キューで serialize して Swift 6 の SendableClosure 制約を回避する
        let q = DispatchQueue(label: "spike.tcp.\(host).\(port)")
        nonisolated(unsafe) var resolved = false
        nonisolated(unsafe) let connRef = conn

        // @Sendable クロージャとしてマークし、キャプチャを nonisolated(unsafe) で許可する
        let finish: @Sendable (Bool) -> Void = { value in
            guard !resolved else { return }
            resolved = true
            connRef.cancel()
            cont.resume(returning: value)
        }

        conn.stateUpdateHandler = { state in
            q.async {
                switch state {
                case .ready:   finish(true)
                case .failed:  finish(false)
                default: break
                }
            }
        }
        conn.start(queue: q)
        q.asyncAfter(deadline: .now() + .seconds(timeoutSec)) { finish(false) }
    }
}

// MARK: - exec ヘルパー

private struct ExecResult { let exitCode: Int32; let stdout: String; let stderr: String }

private final class DataAccum: @unchecked Sendable {
    private let lock = NSLock()
    private var _data = Data()
    func append(_ d: Data) { lock.lock(); defer { lock.unlock() }; _data.append(d) }
    var data: Data { lock.lock(); defer { lock.unlock() }; return _data }
}

private final class ClosureWriter: Writer, @unchecked Sendable {
    private let handler: @Sendable (Data) -> Void
    private let lk = NSLock()
    private var closed = false
    init(_ h: @Sendable @escaping (Data) -> Void) { handler = h }
    func write(_ d: Data) throws { lk.lock(); defer { lk.unlock() }; guard !closed else { return }; handler(d) }
    func close() throws { lk.lock(); defer { lk.unlock() }; closed = true }
}

private func runExecCapture(pod: LinuxPod, containerID: String, args: [String], logger: Logger) async throws -> ExecResult {
    let outAcc = DataAccum(); let errAcc = DataAccum()
    let proc = try await pod.execInContainer(containerID, processID: UUID().uuidString) { cfg in
        cfg.arguments = args
        cfg.environmentVariables = ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"]
        cfg.stdout = ClosureWriter { outAcc.append($0) }
        cfg.stderr = ClosureWriter { errAcc.append($0) }
    }
    try await proc.start()
    let st = try await proc.wait()
    try await proc.delete()
    return ExecResult(
        exitCode: st.exitCode,
        stdout: String(data: outAcc.data, encoding: .utf8) ?? "",
        stderr: String(data: errAcc.data, encoding: .utf8) ?? ""
    )
}

// MARK: - Measurement

struct Measurement {
    let label: String
    let elapsedMs: Double

    @discardableResult
    static func measure<T>(_ label: String, _ block: () async throws -> T) async throws -> (T, Measurement) {
        let start = Date()
        let result = try await block()
        let elapsed = Date().timeIntervalSince(start) * 1000
        return (result, Measurement(label: label, elapsedMs: elapsed))
    }
}
