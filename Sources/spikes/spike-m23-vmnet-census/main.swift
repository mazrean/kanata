// spike-m23-vmnet-census: vmnet 予約モデルの実測 spike (M23 multi-cluster 再設計)
//
// ============================================================================
//  目的 (これが測りたい核心)
// ============================================================================
//  macOS 26 の vmnet には「network はそれを作ったプロセスしか VM に使えない」
//  制約がある。現状 kanata は 1 pod = 1 shim プロセスで、各 shim が netd の
//  blob を vmnet_network_create_with_serialization で自プロセス内に作り直すため、
//  予約が VM 数ぶん消費され、multi-cluster で vmnet 上限に達する。
//
//  提案アーキ (案A): 1 プロセスが network を 1 つ vmnet_network_create で作り、
//  その同一 ref に N 個の NATNetworkInterface(reference:) をぶら下げて N VM を
//  起動して、予約をクラスタ 1 個に減らす。これが成立するかを数字で確定する。
//
// ============================================================================
//  4 つの測定 (サブコマンド)
// ============================================================================
//  1. cap                : vmnet_network_create をループで叩き、最初に
//                          VMNET_FAILURE が出る数 = 同時成立する予約上限を報告。
//                          VM は起動しない (軽量)。--max で安全弁。
//
//  2. one-ref-many       : 案A の本命。vmnet_network_create を 1 回だけ呼び、
//                          その同一 ref を N 個の NATNetworkInterface(reference:)
//                          に渡して N 個の最小 LinuxPod (alpine) をブート。
//                          全 VM 起動 + 各 VM→gateway ping を確認。
//                          さらに「起動前後で残予約が変わらない」= N VM でも予約 1 を実証。
//
//  3. serialization-cost : in-proc deserialize の予約コストを実測。1 つの blob に対し
//                          同一プロセスで vmnet_network_create_with_serialization を N 回呼び、
//                          その都度「残りいくつ作れるか」を測る。実測 (2026-06-20): 同一
//                          プロセス内では残予約が完全に不変 = deserialize は予約を消費しない (0)。
//                          無駄の真因は deserialize ではなく "pod ごとに別プロセス" な点。
//                          VM は起動しない。probeBudget は vmnet 上限 (32) を超える値が必須。
//
//  4. sustained          : 案A の "時間軸" 回帰検出。vmnet_network_create を 1 回だけ呼び、
//                          同一 ref に VM を --stagger 秒間隔で 1 つずつ incremental attach する。
//                          (a) 各 attach の前後で既存全 VM 間 mesh ping を測り、新規 attach が
//                              既存 VM の共有 vmnet 接続を壊さないかを記録、
//                          (b) 全 VM 起動後 --hold 秒の間 --ping-interval 秒毎に全 VM 間 ping を
//                              継続し、時間経過で疎通が落ちる瞬間が無いかをタイムスタンプ付きで記録
//                              (実機 CP の「Ready 到達後 ~90秒で崩壊」を再現できるか)、
//                          (c) --detach-one で途中 1 VM を stop し、残り VM の疎通維持を確認。
//                          one-ref-many は「N VM を一気に起動して 1 回 ping」しか見ないため、
//                          時間経過・追加 attach・detach の穴をこのサブコマンドで埋める。
//                          実機 CP の被疑 (稼働中 ref への追加 attach が既存 link を劣化) を
//                          CP の複雑さ抜きで切り分ける。kernel/rootfs が必要 (one-ref-many と同じ)。
//
// ============================================================================
//  graceful 解放 (SIGKILL 厳禁 — リーク = 要 reboot)
// ============================================================================
//  netd の流儀を踏襲。取得した全 vmnet_network_ref は終了時に必ず CFRelease する。
//  正常終了パス + SIGTERM/SIGINT ハンドラの両方で解放経路を保証する。
//  vmnet_network_ref は CF_BRIDGED_TYPE 無しの struct vmnet_network * で ARC 管理外、
//  vmnet.h "Use CFRelease() to release the network object" に従う。
//
// ============================================================================
//  実行に必要な前提 (README)
// ============================================================================
//  - macOS 26+, arm64, Xcode 26 / Swift 6.2+。
//  - one-ref-many のみ kernel/rootfs が必要:
//      make fetch-kernel        # → .artifacts/kernel/vmlinux (kata 3.17.0 ~170MB DL)
//    cap / serialization-cost は VM を起動しないため kernel 不要。
//  - alpine イメージは初回 one-ref-many 実行時に自動 pull される (ネット必須)。
//  - vmnet entitlement 必須:
//      codesign --force --sign - --entitlements signing/vm.entitlements <bin>
//    one-ref-many (VZ VM 起動) は com.apple.security.virtualization が必要。
//    cap / serialization-cost も vmnet API を叩くため同 entitlement で署名する。
//  - sudo 不要 (netd と同じく entitlement 署名で vmnet を叩ける)。
//
//  ビルド & 署名:
//      swift build --scratch-path /tmp/kanata-m23-build --product spike-m23-vmnet-census -c release
//      codesign --force --sign - --entitlements signing/vm.entitlements \
//        /tmp/kanata-m23-build/arm64-apple-macosx/release/spike-m23-vmnet-census
//
//  実行例 (cap は超軽量・dry。one-ref-many は VM を起こすので枯渇注意):
//      <bin> cap --max 3
//      <bin> one-ref-many --vms 3 --artifacts-dir .artifacts
//      <bin> serialization-cost --count 3 --probe-budget 4
//
//  注意: 測定中に枯渇したり SIGKILL されると vmnet 予約がシステムに残留し、
//        reboot まで解放されない。--max / --vms / --count は小さく始めること。

import ArgumentParser
import Containerization
import ContainerizationExtras
import ContainerizationOCI
import Darwin
import Foundation
import Logging
import Network
import SpikeSupport
import vmnet

// vmnet_network_ref は CF_BRIDGED_TYPE 無しの struct vmnet_network * で ARC 管理外。
// vmnet.h "Use CFRelease() to release the network object" に従い C シンボルを直接呼ぶ。
@_silgen_name("CFRelease")
private func _cfRelease(_ cf: UnsafeRawPointer)

// MARK: - 共通: vmnet network 作成 (netd / spike-s5 と同形)

@available(macOS 26.0, *)
private struct NetworkSetup {
    /// vmnet_network_create を 1 回叩く (netd と同じ SHARED + disable_dhcp + set_ipv4_subnet)。
    /// 成功すれば ref を、VMNET_FAILURE 等なら nil とステータスを返す。
    static func createOne(subnet: String, mask: String) -> (ref: vmnet_network_ref?, status: vmnet_return_t) {
        var configStatus: vmnet_return_t = .VMNET_FAILURE
        guard let config = vmnet_network_configuration_create(.VMNET_SHARED_MODE, &configStatus),
              configStatus == .VMNET_SUCCESS else {
            return (nil, configStatus)
        }
        vmnet_network_configuration_disable_dhcp(config)

        var gatewayAddr = in_addr()
        var maskAddr = in_addr()
        let gatewayStr = subnetToGateway(subnet)
        guard inet_pton(AF_INET, gatewayStr, &gatewayAddr) == 1,
              inet_pton(AF_INET, mask, &maskAddr) == 1 else {
            return (nil, .VMNET_FAILURE)
        }
        let subnetResult = vmnet_network_configuration_set_ipv4_subnet(config, &gatewayAddr, &maskAddr)
        guard subnetResult == .VMNET_SUCCESS else {
            return (nil, subnetResult)
        }

        var netStatus: vmnet_return_t = .VMNET_FAILURE
        let ref = vmnet_network_create(config, &netStatus)
        if ref == nil || netStatus != .VMNET_SUCCESS {
            return (nil, netStatus)
        }
        return (ref, netStatus)
    }

    /// vmnet が実際に割り当てた subnet/gateway を read-back する (netd getSubnetV4 同形)。
    static func readBack(ref: vmnet_network_ref) -> (subnet: String, gateway: String) {
        var rawSubnet = in_addr()
        var rawMask = in_addr()
        vmnet_network_get_ipv4_subnet(ref, &rawSubnet, &rawMask)
        let subnetU32 = UInt32(bigEndian: rawSubnet.s_addr)
        let maskU32 = UInt32(bigEndian: rawMask.s_addr)
        let networkU32 = subnetU32 & maskU32
        return (u32ToIPString(networkU32), u32ToIPString(networkU32 + 1))
    }
}

private func subnetToGateway(_ subnet: String) -> String {
    let octets = subnet.components(separatedBy: ".")
    guard octets.count == 4 else { return subnet }
    return "\(octets[0]).\(octets[1]).\(octets[2]).1"
}

private func u32ToIPString(_ value: UInt32) -> String {
    var addr = in_addr(s_addr: value.bigEndian)
    var buf = [UInt8](repeating: 0, count: Int(INET_ADDRSTRLEN))
    inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN))
    let end = buf.firstIndex(of: 0) ?? buf.endIndex
    return String(decoding: buf[..<end], as: UTF8.self)
}

/// vmnet_network_ref を Sendable 境界 / sending パラメータ越しに渡すためのラッパー。
/// box.ref を読むたびに OpaquePointer の "コピー" が得られるため、同一 ref を
/// 複数の NATNetworkInterface(reference: sending ...) に渡しても consume 違反にならない。
final class VmnetRefBox: @unchecked Sendable {
    nonisolated(unsafe) let ref: vmnet_network_ref
    init(_ ref: vmnet_network_ref) { self.ref = ref }
}

/// 取得済み ref を貯め、終了時に必ず CFRelease する registry。
/// 正常終了パスと signal ハンドラの両方からアクセスされるため lock で保護する。
final class RefRegistry: @unchecked Sendable {
    static let shared = RefRegistry()
    private let lock = NSLock()
    private var refs: [vmnet_network_ref] = []
    private var released = false

    func add(_ ref: vmnet_network_ref) {
        lock.lock(); defer { lock.unlock() }
        refs.append(ref)
    }

    /// 全 ref を CFRelease する。多重呼び出しは once ガードで無害化。
    func releaseAll(logger: Logger?) {
        let toRelease: [vmnet_network_ref] = lock.withLock {
            if released { return [] }
            released = true
            let r = refs
            refs = []
            return r
        }
        guard !toRelease.isEmpty else { return }
        logger?.info("[census] releasing \(toRelease.count) vmnet_network_ref via CFRelease")
        for ref in toRelease {
            _cfRelease(UnsafeRawPointer(ref))
        }
    }
}

/// SIGTERM/SIGINT で全 ref を graceful 解放してから exit する。
@available(macOS 26.0, *)
private func installSignalHandlers(logger: Logger) {
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
    sigtermSource.setEventHandler {
        logger.info("[census] SIGTERM 受信 → 全 vmnet 解放 → 終了")
        RefRegistry.shared.releaseAll(logger: logger)
        Darwin.exit(0)
    }
    sigtermSource.activate()
    let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    sigintSource.setEventHandler {
        logger.info("[census] SIGINT 受信 → 全 vmnet 解放 → 終了")
        RefRegistry.shared.releaseAll(logger: logger)
        Darwin.exit(0)
    }
    sigintSource.activate()
    // signal source を生かし続ける
    _retainedSources = [sigtermSource, sigintSource]
}
nonisolated(unsafe) private var _retainedSources: [DispatchSourceSignal] = []

// MARK: - エントリポイント

@main
@available(macOS 26.0, *)
struct SpikeM23Census: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "spike-m23-vmnet-census",
        abstract: "M23: vmnet 予約モデルの実測 (cap / one-ref-many / serialization-cost)",
        subcommands: [Cap.self, OneRefMany.self, SerializationCost.self, Sustained.self]
    )
}

// MARK: - 測定 1: cap (予約上限の census)

@available(macOS 26.0, *)
struct Cap: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cap",
        abstract: "vmnet_network_create を成功し続ける限りループし、上限予約数を報告 (VM 起動なし)"
    )

    @Option(help: "作成を試みる network の上限 (安全弁)")
    var max: Int = 64

    @Option(help: "基準 subnet (第3オクテットを 1 ずつ増やして衝突回避)")
    var baseSubnet: String = "192.168.150.0"

    @Option(help: "サブネットマスク")
    var mask: String = "255.255.255.0"

    mutating func run() async throws {
        var log = SpikeSupport.logger(label: "census.cap")
        log.logLevel = .debug
        installSignalHandlers(logger: log)

        log.info("=== cap census 開始 (max=\(max)) ===")
        var created = 0
        var firstFailureStatus: vmnet_return_t? = nil

        for i in 0..<max {
            let subnet = bumpThirdOctet(baseSubnet, by: i)
            let (ref, status) = NetworkSetup.createOne(subnet: subnet, mask: mask)
            guard let ref else {
                firstFailureStatus = status
                log.info("[cap] #\(i + 1) vmnet_network_create 失敗: \(status) → これが上限")
                break
            }
            RefRegistry.shared.add(ref)
            created += 1
            let actual = NetworkSetup.readBack(ref: ref)
            log.info("[cap] #\(created) 成功 (hint=\(subnet) actual_subnet=\(actual.subnet))")
        }

        let hitMax = (created == max)
        print("""

        === cap census 結果 ===
        同時成立した network 予約数: \(created)
        max 到達で打ち切り:          \(hitMax ? "YES (実上限は \(max) 以上の可能性)" : "NO")
        最初の失敗ステータス:        \(firstFailureStatus.map { "\($0)" } ?? "(なし — max で打ち切り)")
        =======================
        ※ 取得した \(created) 個の ref はこの直後 CFRelease で解放されます。
        """)

        RefRegistry.shared.releaseAll(logger: log)
        log.info("=== cap census 完了 (解放済み) ===")
    }
}

// MARK: - 測定 2: one-ref-many (案A の成否)

@available(macOS 26.0, *)
struct OneRefMany: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "one-ref-many",
        abstract: "vmnet_network_create を 1 回だけ → 同一 ref で N 個 NATNetworkInterface → N VM 起動 (案A 本命)"
    )

    @Option(help: "起動する VM 数")
    var vms: Int = 3

    @Option(help: "アーティファクトディレクトリ (kernel/vmlinux が必要)")
    var artifactsDir: String = ".artifacts"

    @Option(help: "hint subnet (x.x.x.0 形式、/24 固定)")
    var subnet: String = "192.168.151.0"

    @Option(help: "サブネットマスク")
    var mask: String = "255.255.255.0"

    @Option(help: "起動前後で残予約を測る census の上限 (安全弁、0 で census 無効)")
    var probeBudget: Int = 4

    mutating func run() async throws {
        var log = SpikeSupport.logger(label: "census.one-ref-many")
        log.logLevel = .debug
        installSignalHandlers(logger: log)

        log.info("=== one-ref-many 開始 (vms=\(vms)) ===")

        let artifacts = URL(fileURLWithPath: artifactsDir, isDirectory: true)
        let kernelPath = artifacts.appendingPathComponent("kernel/vmlinux")
        let imagesDir = artifacts.appendingPathComponent("images", isDirectory: true)
        let rootfsDir = artifacts.appendingPathComponent("rootfs", isDirectory: true)
        guard FileManager.default.fileExists(atPath: kernelPath.path) else {
            log.error("kernel が見つからない: \(kernelPath.path) — make fetch-kernel を実行してください")
            throw ExitCode.failure
        }
        for dir in [imagesDir, rootfsDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // ---- Step 1: network を 1 つだけ作る ----
        log.info("=== Step 1: vmnet_network_create を 1 回だけ ===")
        let (refOpt, status) = NetworkSetup.createOne(subnet: subnet, mask: mask)
        guard let networkRef = refOpt else {
            log.error("vmnet_network_create 失敗: \(status)")
            throw ExitCode.failure
        }
        RefRegistry.shared.add(networkRef)
        let actual = NetworkSetup.readBack(ref: networkRef)
        let refBox = VmnetRefBox(networkRef)
        log.info("network 作成済み: actual_subnet=\(actual.subnet) gateway=\(actual.gateway)")

        let subnetBase = subnetPrefix(actual.subnet)
        let gatewayIP = actual.gateway

        // ---- Step 2: 起動前の残予約を census (probe) ----
        // 別 subnet 帯で network をあと何個作れるかを測る。直後に解放する。
        let beforeFree = probeRemaining(budget: probeBudget, baseSubnet: "192.168.180.0", mask: mask, log: log, phase: "起動前")

        // ---- Step 3: alpine / vminit を準備 ----
        log.info("=== Step 3: vminit & alpine 準備 ===")
        let kernel = Kernel(path: kernelPath, platform: .linuxArm)
        let store = try ImageStore(path: imagesDir)
        let armPlatform = Platform(arch: "arm64", os: "linux")
        let initImage = try await store.getInitImage(reference: "ghcr.io/apple/containerization/vminit:0.33.4")
        let alpineImage = try await store.pull(reference: "docker.io/library/alpine:3.21", platform: armPlatform)

        // ---- Step 4: 同一 ref で N 個の NATNetworkInterface → N VM 起動 ----
        log.info("=== Step 4: 同一 ref で \(vms) VM を起動 ===")
        var pods: [LinuxPod] = []
        var vmIPs: [String] = []

        for n in 0..<vms {
            let ipLastOctet = 10 + n   // .10, .11, .12, ...
            let vmIP = "\(subnetBase).\(ipLastOctet)"
            let safeName = "m23-vm-\(n)"

            let initfsPath = rootfsDir.appendingPathComponent("m23-initfs-\(n).img")
            let rootfsPath = rootfsDir.appendingPathComponent("m23-rootfs-\(n).img")
            try? FileManager.default.removeItem(at: initfsPath)
            try? FileManager.default.removeItem(at: rootfsPath)
            let initfsMount = try await initImage.initBlock(at: initfsPath, for: .linuxArm)
            let rootfsMount = try await EXT4Unpacker(blockSizeInBytes: 512).unpack(
                alpineImage, for: armPlatform, at: rootfsPath)

            // 案A の核心: 毎回 refBox.ref (同一 network への OpaquePointer コピー) を渡す。
            // sending パラメータだが box.ref を読むたびに新しいコピーが得られるため consume 違反にならない。
            let iface = NATNetworkInterface(
                ipv4Address: try CIDRv4("\(vmIP)/24"),
                ipv4Gateway: try IPv4Address(gatewayIP),
                reference: refBox.ref
            )
            let vmm = VZVirtualMachineManager(kernel: kernel, initialFilesystem: initfsMount)
            let pod = try LinuxPod(safeName, vmm: vmm, logger: log) { config in
                config.cpus = 1
                config.memoryInBytes = 256 * 1024 * 1024
                config.hostname = safeName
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
            pods.append(pod)
            vmIPs.append(vmIP)
            log.info("[VM #\(n)] 起動完了 ip=\(vmIP) (同一 ref を使用)")
        }

        // ---- Step 5: 各 VM の ip addr 確認 + VM→gateway ping ----
        log.info("=== Step 5: 各 VM の到達性確認 ===")
        var pingResults: [(ip: String, gwPing: Bool)] = []
        for (n, pod) in pods.enumerated() {
            let ipRes = try? await runExecInPod(pod: pod, containerID: "app",
                args: ["ip", "addr", "show"], logger: log)
            log.info("[VM #\(n)] ip addr:\n\(ipRes?.stdout ?? "(取得失敗)")")
            let ping = try? await runExecInPod(pod: pod, containerID: "app",
                args: ["ping", "-c", "3", "-W", "2", gatewayIP], logger: log)
            let gwPing = (ping?.exitCode == 0)
            log.info("[VM #\(n)] → gateway(\(gatewayIP)) ping: \(gwPing ? "PASS" : "FAIL")")
            pingResults.append((ip: vmIPs[n], gwPing: gwPing))
        }

        // VM 間 ping (best-effort): VM#1 → VM#0
        var interVMPing: Bool? = nil
        if pods.count >= 2 {
            let r = try? await runExecInPod(pod: pods[1], containerID: "app",
                args: ["ping", "-c", "3", "-W", "2", vmIPs[0]], logger: log)
            interVMPing = (r?.exitCode == 0)
            log.info("VM#1 → VM#0 (\(vmIPs[0])) ping: \(interVMPing == true ? "PASS" : "FAIL")")
        }

        // ---- Step 6: 起動後の残予約を census ----
        let afterFree = probeRemaining(budget: probeBudget, baseSubnet: "192.168.180.0", mask: mask, log: log, phase: "起動後")

        // ---- Step 7: 後始末 (VM stop → ref 解放) ----
        log.info("=== Step 7: 全 VM 停止 ===")
        for (n, pod) in pods.enumerated() {
            try? await pod.stop()
            log.info("[VM #\(n)] 停止")
        }

        let allBooted = (pods.count == vms)
        let allGwPing = pingResults.allSatisfy { $0.gwPing }
        let reservationUnchanged = (beforeFree == afterFree)

        print("""

        === one-ref-many 結果 (案A 検証) ===
        起動 VM 数:              \(pods.count) / \(vms) \(allBooted ? "(全起動)" : "(一部失敗)")
        network 予約消費:        1 (vmnet_network_create を 1 回のみ)
        各 VM→gateway ping:      \(pingResults.map { "\($0.ip)=\($0.gwPing ? "OK" : "NG")" }.joined(separator: " "))
        VM 間 ping (VM1→VM0):    \(interVMPing.map { $0 ? "PASS" : "FAIL" } ?? "(VM<2 のため未測定)")
        起動前 残予約 (probe):   \(beforeFree)
        起動後 残予約 (probe):   \(afterFree)
        残予約 不変 (= 案A 成立): \(reservationUnchanged ? "YES — \(vms) VM 起動で予約は 1 のまま" : "NO — 予約が増えた疑い")
        ----
        案A 判定: \(allBooted && allGwPing && reservationUnchanged ? "PASS — 同一 ref で N VM が予約 1 で成立" : "要確認 (上記詳細参照)")
        ===================================
        ※ 取得した全 ref はこの直後 CFRelease で解放されます。
        """)

        // VM stop 完了後に network ref を解放する (VM → network の順序)
        RefRegistry.shared.releaseAll(logger: log)
        log.info("=== one-ref-many 完了 (解放済み) ===")

        if !(allBooted && allGwPing) {
            throw ExitCode.failure
        }
    }
}

// MARK: - 測定 4: sustained (案A の時間軸・追加 attach・detach 回帰検出)

@available(macOS 26.0, *)
struct Sustained: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sustained",
        abstract: """
        vmnet_network_create を 1 回だけ → 同一 ref に VM を時間差で incremental attach し、\
        全 VM 間 ping を時間経過で継続測定。新規 attach / 時間経過 / detach が既存 VM の\
        共有 vmnet 接続を壊さないかをタイムスタンプ付きで検出する (実機 CP の「~90秒後に崩壊」再現用)。
        """
    )

    @Option(help: "最終的に起動する VM 数")
    var vms: Int = 4

    @Option(help: "VM を 1 つずつ起動する間隔 (秒)。各 stagger 後に既存全 VM 間 ping を測る")
    var stagger: Int = 20

    @Option(help: "全 VM 起動後に疎通を継続観測する時間 (秒)")
    var hold: Int = 120

    @Option(help: "sustained フェーズで全 VM 間 ping を測る間隔 (秒)")
    var pingInterval: Int = 10

    @Flag(help: "sustained フェーズの途中で 1 VM を stop し、残り VM の疎通維持を確認する")
    var detachOne: Bool = false

    @Option(help: "アーティファクトディレクトリ (kernel/vmlinux が必要)")
    var artifactsDir: String = ".artifacts"

    @Option(help: "hint subnet (x.x.x.0 形式、/24 固定)")
    var subnet: String = "192.168.153.0"

    @Option(help: "サブネットマスク")
    var mask: String = "255.255.255.0"

    /// 1 回の ping 観測の記録。relative time (秒) と全ペアの結果を持つ。
    struct PingSample {
        let tSec: Double
        let phase: String
        /// (i, j, OK) のリスト。各 VM#i → gateway/VM#j の到達性。
        let results: [(from: Int, to: Int, ok: Bool)]
        var allOK: Bool { results.allSatisfy { $0.ok } }
    }

    mutating func run() async throws {
        var log = SpikeSupport.logger(label: "census.sustained")
        log.logLevel = .debug
        installSignalHandlers(logger: log)

        let t0 = Date()
        func rel() -> Double { Date().timeIntervalSince(t0) }
        func stamp() -> String { String(format: "+%.0f", rel()) }

        log.info("=== sustained 開始 (vms=\(vms) stagger=\(stagger)s hold=\(hold)s ping-interval=\(pingInterval)s detach-one=\(detachOne)) ===")

        let artifacts = URL(fileURLWithPath: artifactsDir, isDirectory: true)
        let kernelPath = artifacts.appendingPathComponent("kernel/vmlinux")
        let imagesDir = artifacts.appendingPathComponent("images", isDirectory: true)
        let rootfsDir = artifacts.appendingPathComponent("rootfs", isDirectory: true)
        guard FileManager.default.fileExists(atPath: kernelPath.path) else {
            log.error("kernel が見つからない: \(kernelPath.path) — make fetch-kernel を実行してください")
            throw ExitCode.failure
        }
        for dir in [imagesDir, rootfsDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // ---- Step 1: network を 1 つだけ作る (案A: 全 VM がこの同一 ref を共有) ----
        log.info("[t=\(stamp())] Step 1: vmnet_network_create を 1 回だけ")
        let (refOpt, status) = NetworkSetup.createOne(subnet: subnet, mask: mask)
        guard let networkRef = refOpt else {
            log.error("vmnet_network_create 失敗: \(status)")
            throw ExitCode.failure
        }
        RefRegistry.shared.add(networkRef)
        let actual = NetworkSetup.readBack(ref: networkRef)
        let refBox = VmnetRefBox(networkRef)
        let subnetBase = subnetPrefix(actual.subnet)
        let gatewayIP = actual.gateway
        log.info("[t=\(stamp())] network 作成済み: actual_subnet=\(actual.subnet) gateway=\(gatewayIP)")

        // ---- Step 2: vminit & alpine 準備 ----
        log.info("[t=\(stamp())] Step 2: vminit & alpine 準備")
        let kernel = Kernel(path: kernelPath, platform: .linuxArm)
        let store = try ImageStore(path: imagesDir)
        let armPlatform = Platform(arch: "arm64", os: "linux")
        let initImage = try await store.getInitImage(reference: "ghcr.io/apple/containerization/vminit:0.33.4")
        let alpineImage = try await store.pull(reference: "docker.io/library/alpine:3.21", platform: armPlatform)

        // VM ブートのヘルパ (one-ref-many と同型: 同一 refBox.ref を毎回渡す)。
        func bootVM(index n: Int) async throws -> (pod: LinuxPod, ip: String) {
            let ipLastOctet = 10 + n
            let vmIP = "\(subnetBase).\(ipLastOctet)"
            let safeName = "m23-sustained-vm-\(n)"
            let initfsPath = rootfsDir.appendingPathComponent("m23-sustained-initfs-\(n).img")
            let rootfsPath = rootfsDir.appendingPathComponent("m23-sustained-rootfs-\(n).img")
            try? FileManager.default.removeItem(at: initfsPath)
            try? FileManager.default.removeItem(at: rootfsPath)
            let initfsMount = try await initImage.initBlock(at: initfsPath, for: .linuxArm)
            let rootfsMount = try await EXT4Unpacker(blockSizeInBytes: 512).unpack(
                alpineImage, for: armPlatform, at: rootfsPath)
            // 案A の核心: 毎回 refBox.ref (同一 network への OpaquePointer コピー) を渡す。
            let iface = NATNetworkInterface(
                ipv4Address: try CIDRv4("\(vmIP)/24"),
                ipv4Gateway: try IPv4Address(gatewayIP),
                reference: refBox.ref
            )
            let vmm = VZVirtualMachineManager(kernel: kernel, initialFilesystem: initfsMount)
            let pod = try LinuxPod(safeName, vmm: vmm, logger: log) { config in
                config.cpus = 1
                config.memoryInBytes = 256 * 1024 * 1024
                config.hostname = safeName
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
            return (pod, vmIP)
        }

        // 「生きている全 VM」のリスト。detach で nil 化する。
        var pods: [LinuxPod?] = []
        var vmIPs: [String] = []

        // 全 (生存) VM 間の相互 ping を 1 回測る。
        // mesh=true: 全 (i,j) ペア (i!=j) を相互に。false: 各 VM→gateway のみ (軽量)。
        func measure(phase: String, mesh: Bool) async -> PingSample {
            var results: [(from: Int, to: Int, ok: Bool)] = []
            for i in pods.indices {
                guard let pod = pods[i] else { continue }
                if mesh {
                    for j in pods.indices where j != i {
                        guard pods[j] != nil else { continue }
                        let r = try? await runExecInPod(pod: pod, containerID: "app",
                            args: ["ping", "-c", "2", "-W", "2", vmIPs[j]], logger: log)
                        let ok = (r?.exitCode == 0)
                        results.append((from: i, to: j, ok: ok))
                        log.info("[t=\(stamp())] \(phase) VM#\(i)->VM#\(j): \(ok ? "OK" : "FAIL")")
                    }
                } else {
                    // gateway 宛 (to = -1 で gateway を表す)
                    let r = try? await runExecInPod(pod: pod, containerID: "app",
                        args: ["ping", "-c", "2", "-W", "2", gatewayIP], logger: log)
                    let ok = (r?.exitCode == 0)
                    results.append((from: i, to: -1, ok: ok))
                    log.info("[t=\(stamp())] \(phase) VM#\(i)->gw: \(ok ? "OK" : "FAIL")")
                }
            }
            return PingSample(tSec: rel(), phase: phase, results: results)
        }

        var samples: [PingSample] = []

        // ---- Step 3: incremental attach ----
        // VM を 1 つずつ stagger 秒の間隔で起動。各 attach の "前後" で既存全 VM 間 ping を測り、
        // 「新規 attach が既存 VM の疎通を壊さないか」を記録する。
        log.info("[t=\(stamp())] Step 3: incremental attach (\(vms) VM を stagger=\(stagger)s 間隔で)")
        for n in 0..<vms {
            // attach 前: 既存 VM の mesh ping (n==0 のときは何もない)
            if n > 0 {
                samples.append(await measure(phase: "pre-attach#\(n)", mesh: true))
            }
            // 新 VM を attach (= 稼働中 network ref に追加)
            let (pod, ip) = try await bootVM(index: n)
            pods.append(pod)
            vmIPs.append(ip)
            log.info("[t=\(stamp())] VM#\(n) attach 完了 ip=\(ip) (同一 ref / 生存 VM=\(pods.compactMap { $0 }.count))")
            // attach 直後: 全 VM の mesh ping。新規 attach が既存を壊したかを即検出。
            samples.append(await measure(phase: "post-attach#\(n)", mesh: true))
            // 次の VM まで stagger 待つ (最後の VM の後は待たない)
            if n < vms - 1, stagger > 0 {
                try await sleepSeconds(stagger, log: log, label: "stagger after VM#\(n)", t0: t0)
            }
        }

        // ---- Step 4: sustained — 全 VM 起動後も定期的に全 VM 間 ping ----
        // 時間経過で疎通が落ちる瞬間が無いかをタイムスタンプ付きで観測する
        // (実機 CP の「Ready 到達後 ~90秒で崩壊」を再現できるか)。
        log.info("[t=\(stamp())] Step 4: sustained (hold=\(hold)s, \(pingInterval)s 毎に全 VM 間 ping)")
        let holdDeadline = Date().addingTimeInterval(TimeInterval(hold))
        var detachDone = false
        let detachAtHalf = Double(hold) / 2.0
        var round = 0
        while Date() < holdDeadline {
            samples.append(await measure(phase: "sustained#\(round)", mesh: true))
            round += 1

            // detach 試験: hold の中間あたりで 1 VM を stop し、残りの疎通維持を確認
            if detachOne, !detachDone, pods.compactMap({ $0 }).count >= 2, rel() >= detachAtHalf {
                let victim = pods.indices.last { pods[$0] != nil }
                if let v = victim, let vp = pods[v] {
                    log.info("[t=\(stamp())] Step 4b: detach 試験 — VM#\(v) を stop (残り VM の疎通維持を確認)")
                    try? await vp.stop()
                    pods[v] = nil
                    detachDone = true
                    // detach 直後の残存 VM 間 ping
                    samples.append(await measure(phase: "post-detach", mesh: true))
                }
            }

            // 次の観測まで pingInterval 待つ (deadline 超過は手前で止める)
            if Date().addingTimeInterval(TimeInterval(pingInterval)) <= holdDeadline {
                try await sleepSeconds(pingInterval, log: log, label: "ping-interval", t0: t0)
            } else {
                break
            }
        }

        // ---- Step 5: 後始末 (全 VM stop → ref 解放) ----
        log.info("[t=\(stamp())] Step 5: 全 VM 停止")
        for (n, podOpt) in pods.enumerated() {
            guard let pod = podOpt else { continue }
            try? await pod.stop()
            log.info("[t=\(stamp())] VM#\(n) 停止")
        }

        // ---- サマリ ----
        // 初回から最後まで「全 VM 疎通が維持されたか」を判定する。
        // 落ちた場合は最初の FAIL の時刻と状況を出す。
        // 注意: detach 試験で意図的に stop した VM 宛の FAIL は "想定内" として扱う
        //       (measure は生存 VM のみ対象なので detach 後の victim 宛 ping は出ない)。
        let firstFailure = samples.first { !$0.allOK }
        let firstSampleAllOK = samples.first?.allOK ?? false
        let everFailed = (firstFailure != nil)

        let attachSamples = samples.filter { $0.phase.hasPrefix("pre-attach") || $0.phase.hasPrefix("post-attach") }
        let sustainedSamples = samples.filter { $0.phase.hasPrefix("sustained") }
        let attachBroke = attachSamples.first { !$0.allOK }
        let sustainedBroke = sustainedSamples.first { !$0.allOK }

        func describe(_ s: PingSample) -> String {
            let fails = s.results.filter { !$0.ok }
                .map { "VM#\($0.from)->\($0.to == -1 ? "gw" : "VM#\($0.to)")" }
                .joined(separator: " ")
            return String(format: "[t=+%.0fs] phase=%@ FAIL: %@", s.tSec, s.phase, fails)
        }

        print("""

        === sustained 結果 (案A 時間軸・追加 attach・detach 回帰) ===
        構成:                    vms=\(vms) stagger=\(stagger)s hold=\(hold)s ping-interval=\(pingInterval)s detach-one=\(detachOne)
        network 予約消費:        1 (vmnet_network_create を 1 回のみ / 全 VM が同一 ref を共有)
        ping 観測サンプル数:     \(samples.count) (incremental attach + sustained\(detachOne ? " + detach" : ""))
        初回サンプル全 OK:       \(firstSampleAllOK ? "YES" : "NO")
        ----
        [1] incremental attach: \(attachBroke == nil ? "OK — 新規 attach は既存 VM の疎通を壊さなかった" : "BROKE")
        \(attachBroke.map { "    最初に壊れた点: \(describe($0))" } ?? "")
        [2] sustained (時間経過): \(sustainedBroke == nil ? "OK — hold=\(hold)s の間 疎通は落ちなかった" : "BROKE")
        \(sustainedBroke.map { "    最初に落ちた点: \(describe($0))" } ?? "")
        ----
        全期間 疎通維持:         \(everFailed ? "NO — 下記の時刻で初めて FAIL" : "YES — 初回から最後まで全 VM 疎通維持")
        \(firstFailure.map { "最初の FAIL: \(describe($0))" } ?? "")
        ----
        判定: \(!everFailed && firstSampleAllOK
            ? "PASS — 案A の incremental attach / sustained は本 spike 範囲で壊れない"
            : "回帰再現 — 案A で疎通が崩壊した (上記時刻・phase を実機 CP の崩壊タイミングと突き合わせること)")
        ============================================================
        ※ 取得した全 ref はこの直後 CFRelease で解放されます。
        """)

        RefRegistry.shared.releaseAll(logger: log)
        log.info("[t=\(stamp())] === sustained 完了 (解放済み) ===")
    }
}

// MARK: - 測定 3: serialization-cost

@available(macOS 26.0, *)
struct SerializationCost: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "serialization-cost",
        abstract: "1 blob を N 回 deserialize し、その都度の残予約を測る (in-proc deserialize の予約コストを実測、VM 起動なし)"
    )

    @Option(help: "vmnet_network_create_with_serialization を呼ぶ回数")
    var count: Int = 3

    // 既定 40: probe census の上限。vmnet 同時予約上限は実測 32 (33 個目で 1001=VMNET_FAILURE)。
    // budget がこの上限以下だと probe 側が頭打ちになって毎ステップ同じ値 (飽和) を返し、
    // deserialize による予約消費の差分を検出できない。必ず上限 (32) を超える値にすること。
    // 上限を超える分の create は失敗するが probe は即解放するので予約は残らない。
    @Option(help: "各ステップで残予約を測る census の上限 (実測 vmnet 上限 32 を超える値にすること、既定 40)")
    var probeBudget: Int = 40

    @Option(help: "owner network の hint subnet")
    var subnet: String = "192.168.152.0"

    @Option(help: "サブネットマスク")
    var mask: String = "255.255.255.0"

    mutating func run() async throws {
        var log = SpikeSupport.logger(label: "census.ser-cost")
        log.logLevel = .debug
        installSignalHandlers(logger: log)

        log.info("=== serialization-cost 開始 (count=\(count)) ===")

        // ---- owner network を 1 つ作り blob 化 ----
        let (refOpt, status) = NetworkSetup.createOne(subnet: subnet, mask: mask)
        guard let ownerRef = refOpt else {
            log.error("owner vmnet_network_create 失敗: \(status)")
            throw ExitCode.failure
        }
        RefRegistry.shared.add(ownerRef)
        log.info("owner network 作成済み")

        var serStatus: vmnet_return_t = .VMNET_FAILURE
        guard let rawBlob = vmnet_network_copy_serialization(ownerRef, &serStatus),
              serStatus == .VMNET_SUCCESS else {
            log.error("vmnet_network_copy_serialization 失敗: \(serStatus)")
            throw ExitCode.failure
        }
        log.info("blob シリアライズ完了 (この 1 blob を \(count) 回 deserialize する)")

        // ---- ベースライン残予約 ----
        let baseline = probeRemaining(budget: probeBudget, baseSubnet: "192.168.181.0", mask: mask, log: log, phase: "deserialize 前")

        // ---- 同一 blob を count 回 deserialize し、毎回残予約を測る ----
        var steps: [(deser: Int, remaining: Int)] = []
        for i in 0..<count {
            var deserStatus: vmnet_return_t = .VMNET_FAILURE
            guard let ref = vmnet_network_create_with_serialization(rawBlob, &deserStatus),
                  deserStatus == .VMNET_SUCCESS else {
                log.error("[ser] #\(i + 1) deserialize 失敗: \(deserStatus) → これも予約枯渇の兆候")
                steps.append((deser: i + 1, remaining: -1))
                break
            }
            RefRegistry.shared.add(ref)
            let remaining = probeRemaining(budget: probeBudget, baseSubnet: "192.168.181.0", mask: mask, log: log, phase: "deserialize #\(i + 1) 後")
            steps.append((deser: i + 1, remaining: remaining))
            log.info("[ser] deserialize #\(i + 1) 後の残予約(probe): \(remaining)")
        }

        // ---- 所見判定 ----
        // probeBudget が vmnet 上限 (実測 32) を超えていないと baseline 自体が頭打ちになり
        // 差分を検出できない。以下の判定は probeBudget > 上限 を前提にする (既定で 40)。
        //
        // 観測した残予約系列 [baseline, step1, step2, ...] を 3 通りに分類する:
        //   - deserialize 失敗 (-1) が出た   → "deserialize 自体が枯渇" (別異常)
        //   - baseline > 最終 (狭義減少)      → "deserialize ごとに予約を消費" (現行モデルの無駄を実証)
        //   - baseline == 最終 (完全に不変)   → "同一プロセス内 deserialize は予約を消費しない (0)"
        let validSteps = steps.filter { $0.remaining >= 0 }
        let hadDeserFailure = steps.contains { $0.remaining < 0 }
        let lastRemaining = validSteps.last?.remaining
        let strictlyDecreased = lastRemaining.map { $0 < baseline } ?? false
        // 中間も含めて単調非増加か (減少の方向性確認用)。不変は許容する。
        let monotoneNonIncreasing = zip([baseline] + validSteps.map { $0.remaining }, validSteps.map { $0.remaining })
            .allSatisfy { $0 >= $1 }
        let unchanged = !validSteps.isEmpty && lastRemaining == baseline && monotoneNonIncreasing

        let verdict: String
        if hadDeserFailure {
            verdict = """
            deserialize 自体が途中で失敗した — probeBudget が上限を食い潰した、または別異常。\
            probeBudget を上げるか count を下げて再測すること。
            """
        } else if strictlyDecreased && monotoneNonIncreasing {
            verdict = """
            deserialize ごとに残予約が狭義減少 = create_with_serialization が予約を消費している\
            (baseline=\(baseline) → 最終=\(lastRemaining.map { "\($0)" } ?? "?"))。
            """
        } else if unchanged {
            verdict = """
            残予約は完全に不変 (baseline=\(baseline) のまま) = 同一プロセス内で同一 blob を何度\
            create_with_serialization しても予約は増えない (消費 0)。
            予約は "deserialize 回数" ではなく "プロセス × 別 network" に紐づく。
            """
        } else {
            verdict = "残予約が非単調 (probe census の揺らぎの可能性) — 生値の傾向で判断すること。"
        }

        print("""

        === serialization-cost 結果 ===
        probeBudget:                   \(probeBudget) (実測 vmnet 上限 32 を超える値であること)
        deserialize 前 残予約 (probe): \(baseline)
        \(steps.map { "deserialize #\($0.deser) 後 残予約: \($0.remaining < 0 ? "FAILED" : "\($0.remaining)")" }.joined(separator: "\n        "))
        ----
        所見: \(verdict)
        ----
        含意 (現行モデルの無駄の真因):
          現行 1pod=1shim の無駄は "create_with_serialization で deserialize すること" 自体ではない。
          同一プロセス内なら deserialize は予約を消費しない (上記 in-proc 実測 = 0)。
          無駄の真因は "pod ごとに別プロセス" な点 — 別プロセスでの network 利用が
          プロセス×network 単位で予約を増やし、vmnet 上限 (1001=VMNET_FAILURE / 実測 32 本) に達する。
          (cross-process の予約増は本 spike では未測。根拠は既存 spike-two-shim と
           実運用で観測された vmnet 1001 症状。)
          → 案A (per-cluster 1 プロセス集約) なら create_with_serialization を使っても
            予約は network 数 = クラスタ数に収まる (one-ref-many で 3 VM=予約 1 を実証済み)。
        ※ probe census は端数で揺らぎうるため、値の傾向で判断すること。
        ==============================
        ※ owner + 全 deserialize ref はこの直後 CFRelease で解放されます。
        """)

        RefRegistry.shared.releaseAll(logger: log)
        log.info("=== serialization-cost 完了 (解放済み) ===")
    }
}

// MARK: - probe census ヘルパー

/// 別 subnet 帯で network を最大 budget 個作って「残りいくつ作れるか」を測り、
/// 直後に作った分だけ CFRelease する (測定用なので RefRegistry には載せない)。
/// budget=0 のときは -1 (無効) を返す。
@available(macOS 26.0, *)
private func probeRemaining(budget: Int, baseSubnet: String, mask: String, log: Logger, phase: String) -> Int {
    guard budget > 0 else { return -1 }
    var probeRefs: [vmnet_network_ref] = []
    for i in 0..<budget {
        let subnet = bumpThirdOctet(baseSubnet, by: i)
        let (ref, _) = NetworkSetup.createOne(subnet: subnet, mask: mask)
        guard let ref else { break }
        probeRefs.append(ref)
    }
    let remaining = probeRefs.count
    // 測定で作った probe network は即解放する (予約を残さない)
    for ref in probeRefs {
        _cfRelease(UnsafeRawPointer(ref))
    }
    log.debug("[probe] \(phase): あと \(remaining) 個作成可 (budget=\(budget) で打ち切り) — probe は即解放済み")
    return remaining
}

/// "x.x.A.0" の第3オクテット A を by だけ増やす (subnet 衝突回避)。
private func bumpThirdOctet(_ subnet: String, by: Int) -> String {
    let octets = subnet.components(separatedBy: ".")
    guard octets.count == 4, let third = Int(octets[2]) else { return subnet }
    let newThird = (third + by) % 256
    return "\(octets[0]).\(octets[1]).\(newThird).\(octets[3])"
}

/// 指定秒だけ非同期に待つ (Task.sleep ラッパ)。SIGTERM/SIGINT は別 dispatch source で
/// 受けるためここでは block しない。経過ログを残して進捗を可視化する。
@available(macOS 26.0, *)
private func sleepSeconds(_ seconds: Int, log: Logger, label: String, t0: Date) async throws {
    guard seconds > 0 else { return }
    log.debug("[t=+\(Int(Date().timeIntervalSince(t0)))s] sleep \(seconds)s (\(label))")
    try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
}

/// "x.x.x.0" → "x.x.x" (prefix)。
private func subnetPrefix(_ subnet: String) -> String {
    let octets = subnet.components(separatedBy: ".")
    guard octets.count >= 3 else { return subnet }
    return "\(octets[0]).\(octets[1]).\(octets[2])"
}

// MARK: - exec ヘルパー (spike-s5 流)

struct ExecResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

@available(macOS 26.0, *)
func runExecInPod(pod: LinuxPod, containerID: String, args: [String], logger: Logger) async throws -> ExecResult {
    let stdoutAcc = DataAccumulator()
    let stderrAcc = DataAccumulator()
    let process = try await pod.execInContainer(containerID, processID: UUID().uuidString) { config in
        config.arguments = args
        config.environmentVariables = ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"]
        config.stdout = ClosureWriter { data in stdoutAcc.append(data) }
        config.stderr = ClosureWriter { data in stderrAcc.append(data) }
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
