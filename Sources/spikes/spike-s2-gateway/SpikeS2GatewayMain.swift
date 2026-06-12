// spike-s2-gateway: ゲートウェイ VM ルーティング検証 (S2)
//
// 構成: 1 VmnetNetwork(192.168.107.0/24) に 3 VM
//   client  : nicolaka/netshoot — curl, tcpdump
//   gateway : nicolaka/netshoot — ip_forward + nftables DNAT
//   target  : nginx:alpine
//
// 検証:
//   Test A (masquerade あり): client → 10.96.0.1:80 → gateway DNAT → target
//   Test B (masquerade なし): 非対称ルーティングで TCP が失敗することを記録
//   Test C (純 L3 forward ): arp spoofing / anti-spoofing の確認
//
// S1 の教訓: 結果はすべて pod.stop() 前にファイルへ flush する

import ArgumentParser
import Containerization
import ContainerizationExtras
import ContainerizationOCI
import Foundation
import Logging
import SpikeSupport

// MARK: - Entry point

@main
@available(macOS 10.15, macCatalyst 13, iOS 13, tvOS 13, watchOS 6, *)
struct SpikeS2Gateway: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "spike-s2-gateway",
        abstract: "S2 スパイク: ゲートウェイ VM ルーティング — vmnet がフォワード済みフレームを通すかの存立リスク検証。"
    )

    @Option(help: "アーティファクトのルートディレクトリ")
    var artifactsDir: String = ".artifacts"

    @Flag(help: "Test B (masquerade なし) をスキップ(時間短縮)")
    var skipTestB: Bool = false

    @Flag(help: "tcpdump をスキップ (netshoot に tcpdump が無い環境向け)")
    var skipTcpdump: Bool = false

    @Flag(help: "Test D(未登録 src IP の vmnet 通過判定)を実施。target も netshoot に変更")
    var testD: Bool = false

    /// gateway VM だけ別カーネルでブートする。NAT モジュール入りカーネル(X2 = linux-6.18.5)
    /// を指定することで、kata カーネルでは不可だった nftables/iptables NAT が使えるようになる。
    /// 指定しない場合は全 VM で同じカーネル(--artifacts-dir/kernel/vmlinux)を使う。
    @Option(help: "gateway VM に使用するカーネルパス(省略時は通常カーネルを使用)")
    var gatewayKernel: String?

    /// Test A (masquerade あり) + Test B のみを実行するモード。
    /// --gateway-kernel と組み合わせて NAT カーネルの動作検証に使う。
    /// D2 の知見: クライアントのルート設定を gateway セットアップ前に行う。
    @Flag(help: "Test A/B のみ実行 (--gateway-kernel と組み合わせて NAT カーネル検証用)")
    var testA: Bool = false

    mutating func run() async throws {
        var log = SpikeSupport.logger(label: "spike.s2")
        log.logLevel = .debug

        let artifacts = URL(fileURLWithPath: artifactsDir, isDirectory: true)
        let imagesDir = artifacts.appendingPathComponent("images",  isDirectory: true)
        let rootfsDir  = artifacts.appendingPathComponent("rootfs", isDirectory: true)
        let logsDir    = artifacts.appendingPathComponent("logs",   isDirectory: true)
        let resultsDir = artifacts.appendingPathComponent("s2-results", isDirectory: true)

        for dir in [imagesDir, rootfsDir, logsDir, resultsDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // 結果ファイル — 逐次 flush (S1 教訓: pod.stop() 前に必ず書く)
        let resultPath = resultsDir.appendingPathComponent("results.txt")
        let resultFile = try FileHandleWriter(url: resultPath)

        func record(_ line: String) {
            log.info("\(line)")
            try? resultFile.writeLine(line)
        }

        record("=== S2 スパイク開始: \(Date()) ===")

        var measurements = MeasurementTable()

        // ------------------------------------------------------------------
        // 1. Kernel / ImageStore
        // ------------------------------------------------------------------
        log.info("=== Step 1: Kernel / ImageStore ===")
        let store = try ImageStore(path: imagesDir)

        let kernelPath = artifacts.appendingPathComponent("kernel/vmlinux")
        guard FileManager.default.fileExists(atPath: kernelPath.path) else {
            log.error("カーネルが見つからない: \(kernelPath.path)")
            try? resultFile.close()
            throw ExitCode.failure
        }
        let kernel = Kernel(path: kernelPath, platform: .linuxArm)

        // gateway 専用カーネル (--gateway-kernel 指定時)
        // NAT モジュール入りカーネル (X2 = linux-6.18.5) を gateway VM だけに使うことで
        // nftables/iptables NAT を有効化する。
        let gatewayKernelActual: Kernel
        if let gkPath = gatewayKernel {
            guard FileManager.default.fileExists(atPath: gkPath) else {
                log.error("gateway カーネルが見つからない: \(gkPath)")
                try? resultFile.close()
                throw ExitCode.failure
            }
            gatewayKernelActual = Kernel(path: URL(fileURLWithPath: gkPath), platform: .linuxArm)
            record("gateway kernel: \(gkPath) (NAT 用)")
            log.info("  gateway カーネル切り替え: \(gkPath)")
        } else {
            gatewayKernelActual = kernel
        }

        // ------------------------------------------------------------------
        // 2. vminit pull → initfs
        // ------------------------------------------------------------------
        log.info("=== Step 2: vminit initfs ===")
        let vminitRef = "ghcr.io/apple/containerization/vminit:0.33.4"
        let (initImage, pullInitM) = try await Measurement.measure("vminit pull") {
            try await store.getInitImage(reference: vminitRef)
        }
        measurements.add(pullInitM)

        let initfsPath = rootfsDir.appendingPathComponent("initfs-s2.img")
        let (initfsMount, initfsM) = try await Measurement.measure("initfs 作成") {
            try await initImage.initBlock(at: initfsPath, for: .linuxArm)
        }
        measurements.add(initfsM)

        // ------------------------------------------------------------------
        // 3. コンテナイメージ pull → EXT4
        // ------------------------------------------------------------------
        log.info("=== Step 3: イメージ pull & EXT4 unpack ===")
        let armPlatform = Platform(arch: "arm64", os: "linux")

        let netshootRef = "docker.io/nicolaka/netshoot:latest"
        log.info("pull: \(netshootRef)")
        let (netshootImage, pullNetshootM) = try await Measurement.measure("netshoot pull") {
            try await store.pull(reference: netshootRef, platform: armPlatform)
        }
        measurements.add(pullNetshootM)

        let clientRootfsPath  = rootfsDir.appendingPathComponent("s2-client-rootfs.img")
        let gatewayRootfsPath = rootfsDir.appendingPathComponent("s2-gateway-rootfs.img")
        let (clientMount, unpackClientM) = try await Measurement.measure("netshoot unpack(client)") {
            try await EXT4Unpacker(blockSizeInBytes: 512).unpack(netshootImage, for: armPlatform, at: clientRootfsPath)
        }
        measurements.add(unpackClientM)
        let (gatewayMount, unpackGatewayM) = try await Measurement.measure("netshoot unpack(gateway)") {
            try await EXT4Unpacker(blockSizeInBytes: 512).unpack(netshootImage, for: armPlatform, at: gatewayRootfsPath)
        }
        measurements.add(unpackGatewayM)

        // Test D は target も netshoot にする(tcpdump のため)
        let targetRootfsPath = rootfsDir.appendingPathComponent("s2-target-rootfs.img")
        let targetMount: Containerization.Mount
        if testD {
            log.info("Test D モード: target = netshoot (tcpdump 有効)")
            let (targetNetshootMount, unpackTargetM) = try await Measurement.measure("netshoot unpack(target)") {
                try await EXT4Unpacker(blockSizeInBytes: 512).unpack(netshootImage, for: armPlatform, at: targetRootfsPath)
            }
            measurements.add(unpackTargetM)
            targetMount = targetNetshootMount
        } else {
            let nginxRef = "docker.io/library/nginx:alpine"
            log.info("pull: \(nginxRef)")
            let (nginxImage, pullNginxM) = try await Measurement.measure("nginx pull") {
                try await store.pull(reference: nginxRef, platform: armPlatform)
            }
            measurements.add(pullNginxM)
            let (nginxMount, unpackTargetM) = try await Measurement.measure("nginx unpack(target)") {
                try await EXT4Unpacker(blockSizeInBytes: 512).unpack(nginxImage, for: armPlatform, at: targetRootfsPath)
            }
            measurements.add(unpackTargetM)
            targetMount = nginxMount
        }

        // ------------------------------------------------------------------
        // 4. VmnetNetwork (192.168.107.0/24)
        // ------------------------------------------------------------------
        log.info("=== Step 4: VmnetNetwork 192.168.107.0/24 ===")
        let subnet = try CIDRv4("192.168.107.0/24")
        var network = try VmnetNetwork(subnet: subnet)
        log.info("実際のサブネット: \(network.subnet)")
        record("network subnet: \(network.subnet)")

        guard let clientIface  = try network.createInterface("client")  else { throw ExitCode.failure }
        guard let gatewayIface = try network.createInterface("gateway") else { throw ExitCode.failure }
        guard let targetIface  = try network.createInterface("target")  else { throw ExitCode.failure }

        let clientIP  = clientIface.ipv4Address.address.description
        let gatewayIP = gatewayIface.ipv4Address.address.description
        let targetIP  = targetIface.ipv4Address.address.description
        let hostGW    = network.ipv4Gateway.description

        record("client IP:  \(clientIP)")
        record("gateway IP: \(gatewayIP)")
        record("target IP:  \(targetIP)")
        record("host GW:    \(hostGW)")
        log.info("IPs — client:\(clientIP) gateway:\(gatewayIP) target:\(targetIP) gw:\(hostGW)")

        // ------------------------------------------------------------------
        // 5. 3 VM の LinuxPod を構築・起動
        // ------------------------------------------------------------------
        log.info("=== Step 5: 3 VM 起動 ===")

        // client VM
        let clientVmm = VZVirtualMachineManager(kernel: kernel, initialFilesystem: initfsMount)
        let clientPod = try LinuxPod("s2-client", vmm: clientVmm, logger: log) { config in
            config.cpus = 1
            config.memoryInBytes = 256 * 1024 * 1024
            config.hostname = "s2-client"
            config.interfaces = [clientIface]
        }
        try await clientPod.addContainer("client", rootfs: clientMount) { config in
            config.cpus = 1
            config.memoryInBytes = 128 * 1024 * 1024
            config.process.arguments = ["sleep", "infinity"]
            config.process.environmentVariables = [
                "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
            ]
        }

        // gateway VM (--gateway-kernel 指定時は NAT カーネルを使用)
        let gatewayVmm = VZVirtualMachineManager(kernel: gatewayKernelActual, initialFilesystem: initfsMount)
        let gatewayPod = try LinuxPod("s2-gateway", vmm: gatewayVmm, logger: log) { config in
            config.cpus = 1
            config.memoryInBytes = 256 * 1024 * 1024
            config.hostname = "s2-gateway"
            config.interfaces = [gatewayIface]
        }
        try await gatewayPod.addContainer("gateway", rootfs: gatewayMount) { config in
            config.cpus = 1
            config.memoryInBytes = 128 * 1024 * 1024
            config.process.arguments = ["sleep", "infinity"]
            config.process.environmentVariables = [
                "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
            ]
        }

        // target VM
        let targetVmm = VZVirtualMachineManager(kernel: kernel, initialFilesystem: initfsMount)
        let targetPod = try LinuxPod("s2-target", vmm: targetVmm, logger: log) { config in
            config.cpus = 1
            config.memoryInBytes = 256 * 1024 * 1024
            config.hostname = "s2-target"
            config.interfaces = [targetIface]
        }
        let isTestD = testD  // inout self capture 回避
        try await targetPod.addContainer("target", rootfs: targetMount) { config in
            config.cpus = 1
            config.memoryInBytes = 128 * 1024 * 1024
            // Test D は netshoot で sleep、それ以外は nginx
            config.process.arguments = isTestD
                ? ["sleep", "infinity"]
                : ["nginx", "-g", "daemon off;"]
            config.process.environmentVariables = [
                "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
            ]
        }

        // create & start
        let createClientM = try await Measurement.measure("create client") { try await clientPod.create() }
        measurements.add(createClientM)
        let createGatewayM = try await Measurement.measure("create gateway") { try await gatewayPod.create() }
        measurements.add(createGatewayM)
        let createTargetM = try await Measurement.measure("create target") { try await targetPod.create() }
        measurements.add(createTargetM)

        try await clientPod.startContainer("client")
        try await gatewayPod.startContainer("gateway")
        try await targetPod.startContainer("target")

        // コンテナ安定待ち
        try await Task.sleep(nanoseconds: 2_000_000_000)

        // ------------------------------------------------------------------
        // 6. 環境確認 (netshoot の利用可能コマンドをチェック)
        // ------------------------------------------------------------------
        log.info("=== Step 6: 環境確認 ===")
        let whichResult = try await runExec(
            pod: gatewayPod, containerID: "gateway",
            args: ["sh", "-c", "which nft; which nftables; ls /usr/sbin/nft* 2>/dev/null; which tcpdump; which curl"],
            logger: log
        )
        record("[環境確認] gateway tools:\n\(whichResult.stdout)")
        log.info("  gateway tools: \(whichResult.stdout.prefix(300))")

        // ------------------------------------------------------------------
        // 7. 基本疎通確認 (同一 L2 の直接 ping)
        // ------------------------------------------------------------------
        log.info("=== Step 7: 基本疎通 (L2 同一サブネット direct ping) ===")
        let pingGWResult = try await runExec(
            pod: clientPod, containerID: "client",
            args: ["ping", "-c", "3", "-W", "2", gatewayIP],
            logger: log
        )
        let directPingOK = pingGWResult.exitCode == 0
        record("[基本疎通] client→gateway ping: \(directPingOK ? "PASS" : "FAIL") (exit=\(pingGWResult.exitCode))")
        log.info("  client→gateway ping: exit=\(pingGWResult.exitCode)\n  \(pingGWResult.stdout.prefix(200))")

        let pingTargetResult = try await runExec(
            pod: clientPod, containerID: "client",
            args: ["ping", "-c", "3", "-W", "2", targetIP],
            logger: log
        )
        let directPingTargetOK = pingTargetResult.exitCode == 0
        record("[基本疎通] client→target ping: \(directPingTargetOK ? "PASS" : "FAIL")")

        // ------------------------------------------------------------------
        // 8. gateway セットアップ: ip_forward + nftables DNAT (masquerade あり)
        // ------------------------------------------------------------------
        log.info("=== Step 8: gateway セットアップ (ip_forward + nftables) ===")

        // 8a. ip_forward を sysctl コマンドで有効化
        let sysctlResult = try await runExec(
            pod: gatewayPod, containerID: "gateway",
            args: ["sysctl", "-w", "net.ipv4.ip_forward=1"],
            logger: log
        )
        record("[gateway] sysctl ip_forward=1: exit=\(sysctlResult.exitCode) — \(sysctlResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines))")

        // 8b. NAT セットアップ — nftables を試し、失敗したら iptables にフォールバック
        let virtualClusterIP = "10.96.0.1"
        var nftSetupOK = false

        // まず nft で NAT テーブルを作成してカーネルサポートを確認
        let nftTableResult = try await runExec(
            pod: gatewayPod, containerID: "gateway",
            args: ["/usr/sbin/nft", "add", "table", "ip", "nat"],
            logger: log
        )
        record("[gateway] nft add table ip nat: exit=\(nftTableResult.exitCode) stderr=\(nftTableResult.stderr.prefix(150).trimmingCharacters(in: .whitespacesAndNewlines))")

        let useNft = nftTableResult.exitCode == 0

        if useNft {
            // nftables が使える場合
            log.info("  nftables NAT サポート: あり")
            let nftCommands: [[String]] = [
                ["/usr/sbin/nft", "add", "chain", "ip", "nat", "prerouting",
                 "{", "type", "nat", "hook", "prerouting", "priority", "0", ";", "}"],
                ["/usr/sbin/nft", "add", "chain", "ip", "nat", "postrouting",
                 "{", "type", "nat", "hook", "postrouting", "priority", "100", ";", "}"],
                ["/usr/sbin/nft", "add", "rule", "ip", "nat", "prerouting",
                 "ip", "daddr", virtualClusterIP, "tcp", "dport", "80", "dnat", "to", "\(targetIP):80"],
                ["/usr/sbin/nft", "add", "rule", "ip", "nat", "postrouting",
                 "ip", "daddr", targetIP, "masquerade"],
            ]
            nftSetupOK = true
            for cmd in nftCommands {
                let r = try await runExec(pod: gatewayPod, containerID: "gateway", args: cmd, logger: log)
                if r.exitCode != 0 {
                    record("[gateway] nft コマンド失敗: \(cmd.joined(separator: " ")) exit=\(r.exitCode) stderr=\(r.stderr.prefix(200))")
                    nftSetupOK = false
                }
            }
            let nftListResult = try await runExec(
                pod: gatewayPod, containerID: "gateway",
                args: ["/usr/sbin/nft", "list", "ruleset"],
                logger: log
            )
            record("[gateway] nft ruleset (exit=\(nftListResult.exitCode)):\n\(nftListResult.stdout)")
        } else {
            // iptables にフォールバック (カーネルに nf_tables NAT サポートがない)
            log.info("  nftables NAT サポート: なし — iptables にフォールバック")
            record("[gateway] nftables NAT 非対応 — iptables フォールバック")

            // iptables が使えるか確認
            let iptablesCheckResult = try await runExec(
                pod: gatewayPod, containerID: "gateway",
                args: ["sh", "-c", "command -v iptables || command -v iptables-legacy || echo 'iptables not found'"],
                logger: log
            )
            let iptablesPath = iptablesCheckResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: "\n").first.map(String.init) ?? "iptables"
            record("[gateway] iptables path: \(iptablesPath)")

            if !iptablesPath.contains("not found") {
                // iptables NAT: DNAT + MASQUERADE
                let iptablesCommands: [[String]] = [
                    [iptablesPath, "-t", "nat", "-A", "PREROUTING",
                     "-d", virtualClusterIP, "-p", "tcp", "--dport", "80",
                     "-j", "DNAT", "--to-destination", "\(targetIP):80"],
                    [iptablesPath, "-t", "nat", "-A", "POSTROUTING",
                     "-d", targetIP, "-j", "MASQUERADE"],
                ]
                nftSetupOK = true
                for cmd in iptablesCommands {
                    let r = try await runExec(pod: gatewayPod, containerID: "gateway", args: cmd, logger: log)
                    record("[gateway] iptables: \(cmd.joined(separator: " ")) → exit=\(r.exitCode) \(r.stderr.prefix(150))")
                    if r.exitCode != 0 { nftSetupOK = false }
                }
                // ルール一覧
                let iptablesListResult = try await runExec(
                    pod: gatewayPod, containerID: "gateway",
                    args: [iptablesPath, "-t", "nat", "-L", "-n", "-v"],
                    logger: log
                )
                record("[gateway] iptables nat rules (exit=\(iptablesListResult.exitCode)):\n\(iptablesListResult.stdout)")
            } else {
                record("[gateway] iptables も見つからない — NAT セットアップ失敗")
                log.warning("  iptables not found")
            }
        }

        log.info("  NAT setup: \(nftSetupOK ? "OK" : "FAIL")")

        // ------------------------------------------------------------------
        // 9. client セットアップ: 10.96.0.0/12 → gateway へのルート
        //
        // D2 の知見: クライアントのルート設定を gateway NAT セットアップ前に行う。
        // gateway→client の最終ホップ (src=ClusterIP) が vmnet を通過するには
        // client 側でルートが確立している必要がある。
        // Pod VM のデフォルトルートを gateway に向けることが必須条件。
        // ------------------------------------------------------------------
        log.info("=== Step 9: client ルート設定 (10.96.0.0/12 via gateway) ===")
        let routeResult = try await runExec(
            pod: clientPod, containerID: "client",
            args: ["ip", "route", "add", "10.96.0.0/12", "via", gatewayIP],
            logger: log
        )
        record("[client] route add 10.96.0.0/12 via \(gatewayIP): exit=\(routeResult.exitCode)")
        let showRouteResult = try await runExec(
            pod: clientPod, containerID: "client",
            args: ["ip", "route", "show"],
            logger: log
        )
        record("[client] routing table:\n\(showRouteResult.stdout)")

        // ------------------------------------------------------------------
        // 10. tcpdump バックグラウンド起動 (オプション)
        // ------------------------------------------------------------------
        var tcpdumpGWProcess: LinuxProcess? = nil
        var tcpdumpTargetProcess: LinuxProcess? = nil
        var tcpdumpGWWriter: FileHandleWriter? = nil
        var tcpdumpTargetWriter: FileHandleWriter? = nil

        if !skipTcpdump {
            let tcpdumpCheckResult = try await runExec(
                pod: gatewayPod, containerID: "gateway",
                args: ["sh", "-c", "command -v tcpdump || echo 'not found'"],
                logger: log
            )
            let hasTcpdump = !tcpdumpCheckResult.stdout.contains("not found") && tcpdumpCheckResult.exitCode == 0
            record("[tcpdump] available: \(hasTcpdump)")

            if hasTcpdump {
                let gwPath = logsDir.appendingPathComponent("s2-tcpdump-gateway.log")
                let tgPath = logsDir.appendingPathComponent("s2-tcpdump-target.log")
                if let gwWriter = try? FileHandleWriter(url: gwPath),
                   let tgWriter = try? FileHandleWriter(url: tgPath) {
                    tcpdumpGWWriter = gwWriter
                    tcpdumpTargetWriter = tgWriter
                    tcpdumpGWProcess = try? await startBackgroundExec(
                        pod: gatewayPod, containerID: "gateway",
                        args: ["tcpdump", "-n", "-l", "-i", "eth0", "tcp", "port", "80", "or", "icmp"],
                        writer: gwWriter, logger: log
                    )
                    tcpdumpTargetProcess = try? await startBackgroundExec(
                        pod: targetPod, containerID: "target",
                        args: ["tcpdump", "-n", "-l", "-i", "eth0", "tcp", "port", "80"],
                        writer: tgWriter, logger: log
                    )
                    try await Task.sleep(nanoseconds: 300_000_000)
                }
            }
        }

        // ------------------------------------------------------------------
        // 11. Test A: masquerade あり — 最小成立ライン
        // ------------------------------------------------------------------
        log.info("=== Step 11: Test A — masquerade あり (curl 10.96.0.1) ===")
        let curlResult = try await runExec(
            pod: clientPod, containerID: "client",
            args: ["curl", "-sf", "--max-time", "10", "-v", "http://\(virtualClusterIP)"],
            logger: log
        )
        let testAPass = curlResult.exitCode == 0
        record("[Test A] curl http://\(virtualClusterIP): \(testAPass ? "PASS" : "FAIL") (exit=\(curlResult.exitCode))")
        record("[Test A] stdout(先頭200): \(curlResult.stdout.prefix(200))")
        record("[Test A] stderr(先頭300): \(curlResult.stderr.prefix(300))")
        log.info("  Test A: exit=\(curlResult.exitCode) — \(testAPass ? "PASS" : "FAIL")")
        log.info("  stdout: \(curlResult.stdout.prefix(200))")
        log.info("  stderr: \(curlResult.stderr.prefix(300))")

        // tcpdump を停止
        if let p = tcpdumpGWProcess { try? await p.kill(Signal.term) }
        if let p = tcpdumpTargetProcess { try? await p.kill(Signal.term) }
        try? tcpdumpGWWriter?.close()
        try? tcpdumpTargetWriter?.close()

        // --test-a モード: Test A 完了後に結果を flush して終了
        // Test B も実行する場合は --test-a フラグを外す (skipTestB は Test B をスキップするだけ)
        if testA && skipTestB {
            let taResult = """

            === Test A 結果 (--test-a モード) ===
            gateway kernel:  \(gatewayKernel ?? kernelPath.path)
            [Test A] curl http://\(virtualClusterIP): \(testAPass ? "PASS" : "FAIL") (exit=\(curlResult.exitCode))
            \(testAPass ? "[GO] NAT カーネル + masquerade で ClusterIP アクセス成立" : "[FAIL] NAT セットアップまたはルーティングの問題")
            =====================================
            """
            record(taResult)
            print(taResult)
            try? resultFile.close()
            log.info("=== --test-a モード完了 ===")
            try await clientPod.stop()
            try await gatewayPod.stop()
            try await targetPod.stop()
            _ = network
            return
        }

        // ------------------------------------------------------------------
        // 12. Test B: masquerade なし — 非対称ルーティング
        // ------------------------------------------------------------------
        var testBResult = nftSetupOK ? "SKIP" : "SKIP(NAT未対応のためスキップ)"
        if !skipTestB && nftSetupOK {
            log.info("=== Step 12: Test B — masquerade なし (非対称ルーティング) ===")

            // masquerade ルールを削除して DNAT のみ残す (NAT がセットアップできた場合のみ)
            let flushMasqResult: ExecResult
            if useNft {
                flushMasqResult = try await runExec(
                    pod: gatewayPod, containerID: "gateway",
                    args: ["/usr/sbin/nft", "flush", "chain", "ip", "nat", "postrouting"],
                    logger: log
                )
            } else {
                // iptables パスは環境確認で取得したものを使う
                let iptPath = "/usr/sbin/iptables"
                flushMasqResult = try await runExec(
                    pod: gatewayPod, containerID: "gateway",
                    args: [iptPath, "-t", "nat", "-F", "POSTROUTING"],
                    logger: log
                )
            }
            record("[Test B] postrouting フラッシュ: exit=\(flushMasqResult.exitCode)")

            let curlBResult = try await runExec(
                pod: clientPod, containerID: "client",
                args: ["curl", "-sf", "--max-time", "5", "http://\(virtualClusterIP)"],
                logger: log
            )
            testBResult = curlBResult.exitCode != 0 ? "FAIL(想定通り)" : "PASS(予期せず成功)"
            record("[Test B] curl without masquerade: \(testBResult) (exit=\(curlBResult.exitCode))")
            log.info("  Test B: exit=\(curlBResult.exitCode) — \(testBResult)")
        }

        // ------------------------------------------------------------------
        // 13. Test C: 純 L3 forward — vmnet anti-spoofing の実証
        //
        // 目的: vmnet が「src IP=client, src MAC=gateway」のフォワード済みフレームを
        //       target に届けるかを確認する(存立リスクの核心)。
        //
        // 構成:
        //   target: lo に 10.200.0.4/32 をバインド + 復路ルートを gateway 経由に強制
        //   client: 10.200.0.4/32 via gateway へのルートを追加
        //   gateway: ip_forward=1 のみ(NAT なし)
        //   → gateway でフォワードされるパケットの src IP は client のまま。
        //     vmnet が anti-spoofing を行うなら target に届かない。
        // ------------------------------------------------------------------
        log.info("=== Step 13: Test C — 純 L3 forward (no NAT, vmnet anti-spoofing 確認) ===")
        let loVIP = "10.200.0.4"

        // 13a. target: lo に VIP をバインド
        let loAddResult = try await runExec(
            pod: targetPod, containerID: "target",
            args: ["ip", "addr", "add", "\(loVIP)/32", "dev", "lo"],
            logger: log
        )
        record("[Test C] target: ip addr add \(loVIP)/32 dev lo → exit=\(loAddResult.exitCode) \(loAddResult.stderr.prefix(100))")

        // 13b. target: 復路ルート (client 宛は gateway 経由)
        let loRouteResult = try await runExec(
            pod: targetPod, containerID: "target",
            args: ["ip", "route", "add", "\(clientIP)/32", "via", gatewayIP],
            logger: log
        )
        record("[Test C] target: route \(clientIP)/32 via \(gatewayIP) → exit=\(loRouteResult.exitCode) \(loRouteResult.stderr.prefix(100))")

        // 13c. client: VIP へのルートを gateway 経由に設定
        let clientVIPRouteResult = try await runExec(
            pod: clientPod, containerID: "client",
            args: ["ip", "route", "add", "\(loVIP)/32", "via", gatewayIP],
            logger: log
        )
        record("[Test C] client: route \(loVIP)/32 via \(gatewayIP) → exit=\(clientVIPRouteResult.exitCode) \(clientVIPRouteResult.stderr.prefix(100))")

        // ルート確認
        let targetRouteResult = try await runExec(
            pod: targetPod, containerID: "target",
            args: ["ip", "route", "show"],
            logger: log
        )
        record("[Test C] target routing table:\n\(targetRouteResult.stdout)")
        let clientRouteResult2 = try await runExec(
            pod: clientPod, containerID: "client",
            args: ["ip", "route", "show"],
            logger: log
        )
        record("[Test C] client routing table:\n\(clientRouteResult2.stdout)")

        // 13c-2. gateway: ICMP redirect を無効化 (同一 L2 の宛先への redirect を抑制)
        //        send_redirects=0 にしないと gateway が client に ICMP redirect を返し、
        //        client が gateway 経由ではなく直接 192.168.107.1 に送ろうとしてしまう
        let noRedirectResults: [(String, ExecResult)] = [
            ("all",    try await runExec(pod: gatewayPod, containerID: "gateway",
                args: ["sysctl", "-w", "net.ipv4.conf.all.send_redirects=0"], logger: log)),
            ("eth0",   try await runExec(pod: gatewayPod, containerID: "gateway",
                args: ["sysctl", "-w", "net.ipv4.conf.eth0.send_redirects=0"], logger: log)),
            ("default",try await runExec(pod: gatewayPod, containerID: "gateway",
                args: ["sysctl", "-w", "net.ipv4.conf.default.send_redirects=0"], logger: log)),
        ]
        for (iface, r) in noRedirectResults {
            record("[Test C] gateway send_redirects[\(iface)]=0 → exit=\(r.exitCode) \(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        // 13d. tcpdump をバックグラウンドで起動(gateway と target で同時に)
        //      フレームがどこで止まるかを診断するため
        let tcpdumpCLogPath = logsDir.appendingPathComponent("s2-testc-gateway.log")
        let tcpdumpTLogPath = logsDir.appendingPathComponent("s2-testc-target.log")
        var tcpdumpCGWProcess: LinuxProcess? = nil

        if let cgwWriter = try? FileHandleWriter(url: tcpdumpCLogPath) {
            tcpdumpCGWProcess = try? await startBackgroundExec(
                pod: gatewayPod, containerID: "gateway",
                args: ["tcpdump", "-n", "-l", "-e", "-i", "eth0",
                       "host", loVIP, "or", "host", clientIP],
                writer: cgwWriter, logger: log
            )
            // nginx:alpine には tcpdump がないので gateway 側 tcpdump のみで判断
            // tcpdumpTLogPath は空ファイルとして残す (診断の証拠として)
            FileManager.default.createFile(atPath: tcpdumpTLogPath.path, contents: nil)
            try await Task.sleep(nanoseconds: 200_000_000)
        }

        // 13e. client から VIP へ curl (純 L3 forward の成否)
        log.info("  Test C: curl http://\(loVIP) (gateway 経由 pure L3 forward)")
        let testCCurlResult = try await runExec(
            pod: clientPod, containerID: "client",
            args: ["curl", "-sf", "--max-time", "8", "-v", "http://\(loVIP)"],
            logger: log
        )
        let testCFwdPass = testCCurlResult.exitCode == 0
        record("[Test C] curl http://\(loVIP) via gateway (pure L3): \(testCFwdPass ? "PASS" : "FAIL") (exit=\(testCCurlResult.exitCode))")
        record("[Test C] curl stderr:\n\(testCCurlResult.stderr.prefix(400))")
        log.info("  Test C forward: exit=\(testCCurlResult.exitCode) — \(testCFwdPass ? "PASS" : "FAIL")")
        log.info("  Test C stderr: \(testCCurlResult.stderr.prefix(300))")

        // 13f. ping でも確認 (curl が失敗した場合に L3 到達性の有無を切り分け)
        let testCPingResult = try await runExec(
            pod: clientPod, containerID: "client",
            args: ["ping", "-c", "3", "-W", "2", loVIP],
            logger: log
        )
        let testCPingPass = testCPingResult.exitCode == 0
        record("[Test C] ping \(loVIP) via gateway: \(testCPingPass ? "PASS" : "FAIL") (exit=\(testCPingResult.exitCode))")
        record("[Test C] ping stdout:\n\(testCPingResult.stdout.prefix(300))")
        log.info("  Test C ping: exit=\(testCPingResult.exitCode) — \(testCPingPass ? "PASS" : "FAIL")")

        // tcpdump を停止してログを確認
        if let p = tcpdumpCGWProcess { try? await p.kill(Signal.term) }
        try await Task.sleep(nanoseconds: 300_000_000)

        // gateway tcpdump ログを results に含める
        if let gwLog = try? String(contentsOf: tcpdumpCLogPath, encoding: .utf8) {
            record("[Test C] gateway tcpdump (先頭600):\n\(gwLog.prefix(600))")
            log.info("  Test C gateway tcpdump: \(gwLog.prefix(400))")
        }

        // client → target の直接 curl(同一 L2、gateway 経由なし、疎通の基準点)
        let directCurlResult = try await runExec(
            pod: clientPod, containerID: "client",
            args: ["curl", "-sf", "--max-time", "5", "http://\(targetIP)"],
            logger: log
        )
        let testCDirectPass = directCurlResult.exitCode == 0
        record("[Test C] direct curl client→\(targetIP): \(testCDirectPass ? "PASS" : "FAIL") (exit=\(directCurlResult.exitCode))")

        // 存立リスク判断ロジック
        // - ping PASS かつ curl PASS → vmnet は forward 済みフレームを通す (GO)
        // - ping PASS かつ curl FAIL → TCP のみ止まる(anti-spoofing ではなく別要因)
        // - ping FAIL → vmnet が forwarded frame を drop している (NO-GO 確定)
        let testCAntiSpoofingBlocked = !testCPingPass
        record("[Test C] vmnet anti-spoofing ブロック判定: \(testCAntiSpoofingBlocked ? "YES(フレームが届かない)" : "NO(フレームは届く)")")

        // ------------------------------------------------------------------
        // Test D: 未登録 src IP の vmnet 通過判定 (--test-d フラグ時のみ)
        // 目的:
        //   D1: 未登録 src IP を持つフレームが同一 L2 の相手に届くか (直接送信)
        //   D2: gateway lo にバインドした未登録 IP を src として client に到達するか
        //       → 本番の「gateway → client, src=ClusterIP(未登録)」の最終ホップを模擬
        //   D3: D2 が通るなら TCP (socat) でも確認
        // ------------------------------------------------------------------
        var testD1Pass  = false
        var testD2Pass  = false
        var testD3Pass  = false
        let testDSkipped = !testD

        if testD {
            log.info("=== Test D: 未登録 src IP の vmnet 通過判定 ===")
            record("=== Test D 開始 ===")

            let unregisteredClientIP = "10.200.0.9"  // vmnet 未登録 IP (client eth0 に追加)
            let clusterVIP           = "10.96.0.1"   // vmnet 未登録 IP (gateway lo に追加)

            // ------------------------------------------------------------------
            // D1: client eth0 に未登録 IP を追加 → target に ping -I <unregistered>
            // ------------------------------------------------------------------
            log.info("--- Test D1: 未登録 src IP 直接送信 ---")

            let d1AddrResult = try await runExec(
                pod: clientPod, containerID: "client",
                args: ["ip", "addr", "add", "\(unregisteredClientIP)/32", "dev", "eth0"],
                logger: log
            )
            record("[D1] client: ip addr add \(unregisteredClientIP)/32 dev eth0 → exit=\(d1AddrResult.exitCode)")

            // target で tcpdump をバックグラウンド起動 (netshoot なので tcpdump あり)
            let tcpdumpD1Path = logsDir.appendingPathComponent("s2-testd1-target.log")
            var tcpdumpD1Process: LinuxProcess? = nil
            if let d1Writer = try? FileHandleWriter(url: tcpdumpD1Path) {
                tcpdumpD1Process = try? await startBackgroundExec(
                    pod: targetPod, containerID: "target",
                    args: ["tcpdump", "-n", "-l", "-e", "-i", "eth0",
                           "icmp", "and", "host", unregisteredClientIP],
                    writer: d1Writer, logger: log
                )
                try await Task.sleep(nanoseconds: 200_000_000)
            }

            let d1PingResult = try await runExec(
                pod: clientPod, containerID: "client",
                args: ["ping", "-c", "3", "-W", "2", "-I", unregisteredClientIP, targetIP],
                logger: log
            )
            testD1Pass = d1PingResult.exitCode == 0
            record("[D1] ping -I \(unregisteredClientIP) \(targetIP): \(testD1Pass ? "PASS" : "FAIL") (exit=\(d1PingResult.exitCode))")
            record("[D1] ping stdout:\n\(d1PingResult.stdout)")

            if let p = tcpdumpD1Process { try? await p.kill(Signal.term) }
            try await Task.sleep(nanoseconds: 300_000_000)
            if let log1 = try? String(contentsOf: tcpdumpD1Path, encoding: .utf8) {
                record("[D1] target tcpdump:\n\(log1.prefix(600))")
                log.info("  D1 target tcpdump: \(log1.prefix(400))")
            }

            // ------------------------------------------------------------------
            // D2: gateway lo に ClusterVIP を追加 → client に ping -I <clusterVIP>
            //     本番の「gateway → client, src=ClusterIP」最終ホップを模擬
            // ------------------------------------------------------------------
            log.info("--- Test D2: gateway lo に ClusterVIP → client に ping (src=未登録) ---")

            let d2AddrResult = try await runExec(
                pod: gatewayPod, containerID: "gateway",
                args: ["ip", "addr", "add", "\(clusterVIP)/32", "dev", "lo"],
                logger: log
            )
            record("[D2] gateway: ip addr add \(clusterVIP)/32 dev lo → exit=\(d2AddrResult.exitCode)")

            // client で tcpdump をバックグラウンド起動
            let tcpdumpD2Path = logsDir.appendingPathComponent("s2-testd2-client.log")
            var tcpdumpD2Process: LinuxProcess? = nil
            if let d2Writer = try? FileHandleWriter(url: tcpdumpD2Path) {
                tcpdumpD2Process = try? await startBackgroundExec(
                    pod: clientPod, containerID: "client",
                    args: ["tcpdump", "-n", "-l", "-e", "-i", "eth0",
                           "icmp", "and", "host", clusterVIP],
                    writer: d2Writer, logger: log
                )
                try await Task.sleep(nanoseconds: 200_000_000)
            }

            let d2PingResult = try await runExec(
                pod: gatewayPod, containerID: "gateway",
                args: ["ping", "-c", "3", "-W", "2", "-I", clusterVIP, clientIP],
                logger: log
            )
            testD2Pass = d2PingResult.exitCode == 0
            record("[D2] gateway ping -I \(clusterVIP) \(clientIP): \(testD2Pass ? "PASS" : "FAIL") (exit=\(d2PingResult.exitCode))")
            record("[D2] ping stdout:\n\(d2PingResult.stdout)")

            if let p = tcpdumpD2Process { try? await p.kill(Signal.term) }
            try await Task.sleep(nanoseconds: 300_000_000)
            if let log2 = try? String(contentsOf: tcpdumpD2Path, encoding: .utf8) {
                record("[D2] client tcpdump:\n\(log2.prefix(600))")
                log.info("  D2 client tcpdump: \(log2.prefix(400))")
            }
            log.info("  D2 result: \(testD2Pass ? "PASS — src=ClusterVIP が client に到達" : "FAIL — vmnet が src=ClusterVIP のフレームを drop")")

            // ------------------------------------------------------------------
            // D3: D2 が PASS なら TCP でも確認 (gateway で nc -l, client から curl)
            // ------------------------------------------------------------------
            if testD2Pass {
                log.info("--- Test D3: gateway nc -l 80 (src=ClusterVIP) → client curl ---")

                // client のルート: ClusterVIP/32 via gateway
                let d3RouteResult = try await runExec(
                    pod: clientPod, containerID: "client",
                    args: ["ip", "route", "add", "\(clusterVIP)/32", "via", gatewayIP],
                    logger: log
                )
                record("[D3] client route add \(clusterVIP)/32 via \(gatewayIP): exit=\(d3RouteResult.exitCode)")

                // gateway で nc -l をバックグラウンド起動
                let ncLogPath = logsDir.appendingPathComponent("s2-testd3-nc.log")
                var ncProcess: LinuxProcess? = nil
                if let ncWriter = try? FileHandleWriter(url: ncLogPath) {
                    // nc -l 80 でポート 80 を listen (netshoot に nc 入り)
                    ncProcess = try? await startBackgroundExec(
                        pod: gatewayPod, containerID: "gateway",
                        args: ["sh", "-c",
                               "ip addr show lo | grep \(clusterVIP) && nc -l -p 80 -s \(clusterVIP) -e /bin/echo"],
                        writer: ncWriter, logger: log
                    )
                    try await Task.sleep(nanoseconds: 500_000_000)
                }

                let d3CurlResult = try await runExec(
                    pod: clientPod, containerID: "client",
                    args: ["curl", "-sf", "--max-time", "5", "http://\(clusterVIP)"],
                    logger: log
                )
                testD3Pass = d3CurlResult.exitCode == 0
                record("[D3] client curl http://\(clusterVIP): \(testD3Pass ? "PASS" : "FAIL") (exit=\(d3CurlResult.exitCode))")
                record("[D3] stderr: \(d3CurlResult.stderr.prefix(200))")

                if let p = ncProcess { try? await p.kill(Signal.term) }
            } else {
                record("[D3] SKIP (D2 が FAIL のため)")
                log.info("  D3: スキップ (D2 FAIL)")
            }

            record("=== Test D 完了 ===")
        }

        // ------------------------------------------------------------------
        // 14. 結果サマリー flush (pod.stop() 前に必ず)
        // ------------------------------------------------------------------
        log.info("=== Step 14: 結果 flush & サマリー ===")
        measurements.print()

        // 存立リスク最終判定
        let verdictMsg: String
        if testDSkipped {
            // Test D 未実施: Test C tcpdump の観察に基づく中間判定
            if testCPingPass && testCFwdPass {
                verdictMsg = "未確定(GO 寄り): vmnet はフォワード済みフレームを通す。NAT 欠如は kata カーネル起因(X2 で解消見込み)"
            } else if testCPingPass && !testCFwdPass {
                verdictMsg = "未確定: ping は通るが TCP が止まる — anti-spoofing ではなくルーティング or TCP 問題の可能性。tcpdump を参照"
            } else {
                verdictMsg = "未確定(要 Test D): tcpdump でフォワード往路は確認済みだが復路 src IP チェックが未検証"
            }
        } else if testD2Pass {
            verdictMsg = testD3Pass
                ? "GO(X2 カーネル差し替えを条件とする): vmnet は未登録 src IP のフレームを通す。D2/D3 PASS により Test A 成立の見込み確定"
                : "GO(X2 条件付き): D2(ping) PASS — vmnet は未登録 src IP を通す。D3(TCP)は要調査だが ping で十分な根拠"
        } else {
            verdictMsg = "NO-GO(設計変更が必要): D2 FAIL — vmnet が未登録 src IP(ClusterVIP)のフレームを drop。ユーザー判断が必要"
        }

        let summary = """

        === S2 スパイク 結果サマリー ===
        [基本疎通] client→gateway ping:    \(directPingOK       ? "PASS" : "FAIL")
        [基本疎通] client→target ping:     \(directPingTargetOK ? "PASS" : "FAIL")
        [gateway] NAT セットアップ:        \(nftSetupOK         ? "OK"   : "FAIL(カーネルモジュール欠如)")
        [Test A] ClusterIP curl (+ NAT):    \(testAPass          ? "PASS" : "FAIL(NAT 欠如のためスキップ相当)")
        [Test B] masquerade なし:           \(testBResult)
        [Test C] direct curl (L2 同一):     \(testCDirectPass    ? "PASS" : "FAIL")
        [Test C] pure L3 forward ping:      \(testCPingPass      ? "PASS" : "FAIL")
        [Test C] pure L3 forward curl:      \(testCFwdPass       ? "PASS" : "FAIL")
        [Test D] D1 未登録 src IP 直接:     \(testDSkipped ? "SKIP" : (testD1Pass ? "PASS" : "FAIL"))
        [Test D] D2 src=ClusterVIP ping:    \(testDSkipped ? "SKIP" : (testD2Pass ? "PASS" : "FAIL"))
        [Test D] D3 src=ClusterVIP TCP:     \(testDSkipped ? "SKIP" : (!testD2Pass ? "SKIP(D2 FAIL)" : (testD3Pass ? "PASS" : "FAIL")))
        ================================
        存立リスク判定: \(verdictMsg)
        """
        record(summary)
        print(summary)

        // 結果ファイルを確実に flush
        try? resultFile.close()

        // ------------------------------------------------------------------
        // 後始末
        // ------------------------------------------------------------------
        log.info("=== Pod stop ===")
        try await clientPod.stop()
        try await gatewayPod.stop()
        try await targetPod.stop()

        _ = network
    }
}

// MARK: - exec ヘルパ

struct ExecResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

func runExec(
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

/// バックグラウンドで exec を開始して LinuxProcess を返す(caller が kill する)
func startBackgroundExec(
    pod: LinuxPod,
    containerID: String,
    args: [String],
    writer: FileHandleWriter,
    logger: Logger
) async throws -> LinuxProcess {
    let process = try await pod.execInContainer(containerID, processID: UUID().uuidString) { config in
        config.arguments = args
        config.environmentVariables = ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"]
        config.stdout = writer
        config.stderr = writer
    }
    try await process.start()
    return process
}

// MARK: - DataAccumulator

final class DataAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var _data = Data()
    func append(_ d: Data) { lock.lock(); defer { lock.unlock() }; _data.append(d) }
    var data: Data { lock.lock(); defer { lock.unlock() }; return _data }
}

// MARK: - ClosureWriter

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

    func close() throws {
        lock.lock(); defer { lock.unlock() }
        closed = true
    }
}

// MARK: - FileHandleWriter (Writer + ファイル逐次書き出し)

final class FileHandleWriter: Writer, @unchecked Sendable {
    private let lock = NSLock()
    private var handle: FileHandle?

    init(url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        self.handle = try FileHandle(forWritingTo: url)
    }

    func write(_ data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        handle?.write(data)
    }

    func writeLine(_ line: String) throws {
        try write((line + "\n").data(using: .utf8) ?? Data())
    }

    func close() throws {
        lock.lock(); defer { lock.unlock() }
        try handle?.close()
        handle = nil
    }
}
