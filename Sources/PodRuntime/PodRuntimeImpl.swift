// PodRuntimeImpl — PodRuntime プロトコルの本実装
//
// 責務:
//   - kanata-pod-shim を spawn して CreatePod RPC を送信
//   - run-dir (default ~/.kanata/run) に socket/pid/ip ファイルを永続化
//   - kanata 再起動後に生存 shim を再接続 (recoverPods)
//   - IP プールを podSubnet から管理 (.2 〜 .254)
//
// run-dir のデフォルトは ~/.kanata/run (非 root で書ける)。
// M8 で launchd 化して root 運用する際は /var/run/kanata に変更すること。
//
// shim 起動フロー:
//   1. IP を割り当て
//   2. Process.run() で kanata-pod-shim を spawn
//   3. stdout から "READY:<socketPath>:" を待つ (30s タイムアウト)
//   4. CreatePod RPC を送信 → 応答で Running とみなす
//   5. run-dir にメタデータを永続化

import Containerization
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import KanataCore
import KanataShimAPI
import Logging
import NIOCore
import NIOPosix
import PodHost
import vmnet
import VmnetSupport

// MARK: - PodRuntimeImpl

public actor PodRuntimeImpl: PodRuntime, ContainerRestarter {
    /// ゲートウェイ擬似 Pod の固定 UID。
    /// recoverPods / getPodStatus の status 報告から除外するために使う。
    public static let gatewayUID = "kanata-gateway"

    private let shimBinary: String
    private let kernelPath: String
    private let artifactsDir: String
    /// kanata-probe バイナリを含む host 側ディレクトリ (例: .build/kanata-probe)。
    /// shim が VM 内 /run/kanata/bin に ro virtiofs share でマウントする。
    private let probeBinDir: String
    private let netdService: String
    private let runDir: String
    private let podSubnet: String   // e.g. "192.168.200.0"
    /// ClusterFirst 時に使用するクラスタ DNS サーバー IP (デフォルト: 10.96.0.10)
    private let clusterDNS: String
    /// クラスタドメイン (デフォルト: cluster.local)
    private let clusterDomain: String
    let logger: Logger

    // 生存中の shim 情報
    var runningShims: [String: ShimEntry] = [:]  // uid → entry
    // 起動中 (startPod が進行中) の Pod UID セット。
    // getPodStatus が nil を返すとPodController が再起動を試みるのを防ぐため、
    // startPod 実行中は "Pending" を返す。
    private var startingPods: Set<String> = []
    // 再起動中 (restartPod が進行中) の Pod UID セット。二重再起動を防ぐ。
    private var restartingPods: Set<String> = []
    // 割り当て済み IP セット
    private var allocatedIPs: Set<String> = []
    // shim exit 時に PodController へ通知するコールバック
    private var exitCallback: (@Sendable (String) async -> Void)?

    // MARK: - M23 Stage B: in-process pod-host モード

    /// in-process モードが有効か。vmnetSubnet/vmnetMask 指定時に true。
    /// true のとき shim を spawn せず、PodShimService をプロセス内で直接保持して VM を起動する。
    private let inProcessMode: Bool
    /// in-process モードで vmnet network を作るときの hint subnet (x.x.x.0)。
    private let vmnetSubnet: String
    /// in-process モードで vmnet network を作るときの mask。
    private let vmnetMask: String
    /// クラスタで 1 つだけ所有する vmnet network。全 pod の NATNetworkInterface がこの ref を共有する。
    /// 初回 ensureNetworkOwner() で遅延生成し、release() は stopAllPods / deinit で 1 回だけ。
    /// 型は AnyObject (VmnetSupport.VmnetNetworkOwner) で保持し、利用側で macOS 26 ガード下にキャストする。
    private var networkOwnerBox: AnyObject?
    /// network 解放済みフラグ (二重解放ガード)。
    private var networkReleased: Bool = false

    // MARK: - M23 CP 収束修正: loopback gRPC 専用 ELG
    //
    // in-process モードでは 1 プロセス内に N 個の loopback Exec gRPC server と
    // 全 probe/exec client が同居する。これらが grpc-swift の singleton ELG を
    // 奪い合うと、N 個目の VM 起動で ELG が飽和し、probe と host→apiserver client が
    // 同時 timeout して control plane が崩壊する。
    // そこで loopback gRPC (server/exec/probe) を singleton から隔離した専用 ELG に
    // 載せる。shim-spawn 経路は従来どおり singleton を使うため不変。
    private var loopbackELGBox: MultiThreadedEventLoopGroup?
    private var loopbackELGShutdown: Bool = false

    /// loopback gRPC が使う EventLoopGroup を返す。
    /// in-process のときだけ専用 MTELG (遅延生成)、それ以外は singleton を返す。
    /// これによりレガシー shim-spawn 経路は不変のまま保たれる。
    public func loopbackEventLoopGroup() -> any EventLoopGroup {
        guard inProcessMode else { return .singletonMultiThreadedEventLoopGroup }
        if let g = loopbackELGBox { return g }
        // コア数連動でスレッド数を決定する。VM 数増加による ELG 飽和耐性を確保しつつ、
        // 1-2 コア環境でも下限 4 を保証して最低限の並列度を維持する。
        let threads = max(4, ProcessInfo.processInfo.activeProcessorCount)
        let g = MultiThreadedEventLoopGroup(numberOfThreads: threads)
        loopbackELGBox = g
        logger.info("PodRuntime: loopback 専用 ELG を生成", metadata: ["threads": .stringConvertible(threads)])
        return g
    }

    /// loopback 専用 ELG を 1 回だけ graceful shutdown する (二重 shutdown ガード)。
    private func shutdownLoopbackELG() {
        guard inProcessMode, !loopbackELGShutdown else { return }
        loopbackELGShutdown = true
        if let g = loopbackELGBox {
            logger.info("PodRuntime: loopback 専用 ELG を解放")
            try? g.syncShutdownGracefully()
            loopbackELGBox = nil
        }
    }
    /// in-process モードで明示停止中の Pod UID。onPodExited による restart 誤発火を防ぐ。
    private var stoppingPods: Set<String> = []
    /// onPodExited で代表 exit code をメモリ内に保持する (in-process: ファイル経由でなく直接受け取る)。
    private var inProcessExitCodes: [String: Int32] = [:]

    public init(
        shimBinary: String,
        kernelPath: String,
        artifactsDir: String = ".artifacts",
        probeBinDir: String = ".build/kanata-probe",
        netdService: String = "io.kanata.netd",
        // デフォルトは ~/.kanata/run (非 root で書ける)。M8 launchd 化後は /var/run/kanata に変更。
        runDir: String = "\(NSHomeDirectory())/.kanata/run",
        podSubnet: String = "192.168.200.0",
        clusterDNS: String = "10.96.0.10",
        clusterDomain: String = "cluster.local",
        // M23 Stage B: in-process pod-host モード。
        //   - inProcessMode=true のとき shim を spawn せず PodShimService をプロセス内で直接保持する。
        //     クラスタで vmnet network を 1 つ所有し全 pod で共有する (予約 1/クラスタ)。
        //   - false (デフォルト) は従来の shim spawn 経路 (後方互換・既存テスト緑)。
        // vmnetSubnet/vmnetMask は network 作成 hint。未指定なら podSubnet/  /24 を使う。
        inProcessMode: Bool = false,
        vmnetSubnet: String? = nil,
        vmnetMask: String = "255.255.255.0",
        logger: Logger
    ) {
        self.shimBinary = shimBinary
        self.kernelPath = kernelPath
        self.artifactsDir = artifactsDir
        self.probeBinDir = probeBinDir
        self.netdService = netdService
        self.runDir = runDir
        self.podSubnet = podSubnet
        self.clusterDNS = clusterDNS
        self.clusterDomain = clusterDomain
        self.inProcessMode = inProcessMode
        self.vmnetSubnet = vmnetSubnet ?? podSubnet
        self.vmnetMask = vmnetMask
        self.logger = logger
    }

    // MARK: - M23 Stage B: クラスタ network 所有

    /// クラスタの vmnet network を遅延生成して所有する。既に生成済みならそれを返す。
    /// 同一 ref を全 pod の NATNetworkInterface(reference:) に共有する (予約 1/クラスタ)。
    @available(macOS 26.0, *)
    private func ensureNetworkOwner() throws -> VmnetNetworkOwner {
        if let box = networkOwnerBox as? VmnetNetworkOwner {
            return box
        }
        let owner = try VmnetNetworkOwner.create(subnet: vmnetSubnet, mask: vmnetMask)
        networkOwnerBox = owner
        logger.info("PodRuntime: vmnet network created (cluster-owned)", metadata: [
            "hint_subnet": .string(vmnetSubnet),
            "actual_subnet": .string(owner.actualSubnet),
            "actual_gateway": .string(owner.actualGateway),
        ])
        return owner
    }

    /// vmnet が実際に割り当てた subnet (".0" 形式) を返す。
    /// Stage C / run-node が PKI (SAN/IP) 生成に使う surface。network 未生成なら生成してから返す。
    /// in-process モード以外では nil。
    public func actualSubnet() async -> String? {
        guard inProcessMode else { return nil }
        guard #available(macOS 26.0, *) else { return nil }
        do {
            return try ensureNetworkOwner().actualSubnet
        } catch {
            logNetworkOwnerFailure(error, context: "actualSubnet")
            return nil
        }
    }

    /// vmnet が実際に割り当てた gateway IP (".1") を返す。Stage C surface。
    public func actualGateway() async -> String? {
        guard inProcessMode else { return nil }
        guard #available(macOS 26.0, *) else { return nil }
        do {
            return try ensureNetworkOwner().actualGateway
        } catch {
            logNetworkOwnerFailure(error, context: "actualGateway")
            return nil
        }
    }

    /// VmnetNetworkOwner.create の throw を握り潰さず、message と vmnet_return_t の
    /// rawValue を run-node ログに完全な形で残す。どの API (configuration/set_subnet/create)
    /// が、どの status で失敗したかを surface する。
    private func logNetworkOwnerFailure(_ error: Error, context: String) {
        if let vmnetError = error as? VmnetError {
            var metadata: Logger.Metadata = [
                "context": .string(context),
                "hint_subnet": .string(vmnetSubnet),
                "hint_mask": .string(vmnetMask),
                "message": .string(vmnetError.message),
            ]
            if let status = vmnetError.status {
                metadata["status_raw"] = .stringConvertible(status.rawValue)
                metadata["status"] = .string("\(status)")
            }
            logger.error("PodRuntime: vmnet network create failed", metadata: metadata)
        } else {
            logger.error("PodRuntime: vmnet network create failed (non-VmnetError)", metadata: [
                "context": .string(context),
                "hint_subnet": .string(vmnetSubnet),
                "hint_mask": .string(vmnetMask),
                "error": .string("\(error)"),
            ])
        }
    }

    // MARK: - setExitCallback

    public func setExitCallback(_ callback: @escaping @Sendable (String) async -> Void) async {
        exitCallback = callback
    }

    // MARK: - gatewaySocketPath

    /// ゲートウェイ擬似 Pod の shim socket パスを返す。
    /// GatewayVM が Exec RPC を直接 UDS に送るために使う。
    /// ゲートウェイ shim が起動済みの場合のみ非 nil。
    public func gatewaySocketPath() -> String? {
        guard let entry = runningShims[Self.gatewayUID] else { return nil }
        return entry.socketPath
    }

    /// ゲートウェイ擬似 Pod の IP (.1) が既に割り当て済みかどうかを確認し、
    /// 未登録なら allocatedIPs に追加して二重払い出しを防ぐ。
    /// GatewayVM が ensureRunning で startPod を呼ぶ前に呼ぶ。
    public func reserveGatewayIP(_ ip: String) {
        allocatedIPs.insert(ip)
    }

    /// 固定 IP を IP プールに予約する。static pod など外部で IP が決まっている場合に使う。
    /// allocatedIPs に登録するだけで、採番は行わない(reserveGatewayIP と同じパターン)。
    public func reservePodIP(_ ip: String) async {
        allocatedIPs.insert(ip)
    }

    /// recoverPods より先に GatewayVM.ensureRunning が呼ばれた場合に、
    /// 生存中のゲートウェイ shim を runningShims に手動登録する。
    /// IP 予約 + shim 再接続を行い、以後 gatewaySocketPath() が値を返す。
    public func reattachGateway(socketPath: String, pidFilePath: String, gatewayIP: String) async {
        guard let pidStr = try? String(contentsOfFile: pidFilePath, encoding: .utf8),
              let pid = Int32(pidStr.trimmingCharacters(in: .whitespacesAndNewlines)),
              kill(pid, 0) == 0
        else {
            logger.warning("PodRuntime: reattachGateway: pid file not found or shim dead")
            return
        }

        allocatedIPs.insert(gatewayIP)

        // Status RPC でブート時刻を取得
        let bootTime: Date
        if let statusResp = await callStatus(socketPath: socketPath) {
            bootTime = Date(timeIntervalSince1970: TimeInterval(statusResp.bootTime))
        } else {
            bootTime = Date()
        }

        // CoreDNS は ADR-0016 により CP static pod へ移設済み。gw コンテナのみ。
        let gwPod = PodSpec(
            uid: Self.gatewayUID,
            namespace: "kube-system",
            name: "kanata-gateway",
            containers: [
                ContainerSpec(name: "gw", image: "docker.io/kanata/gateway:latest",
                              command: ["sleep", "infinity"]),
            ],
            podIP: gatewayIP,
            restartPolicy: .always
        )

        let entry = ShimEntry(
            uid: Self.gatewayUID,
            process: Process(),
            socketPath: socketPath,
            pidFilePath: pidFilePath,
            assignedIP: gatewayIP,
            bootTime: bootTime,
            pod: gwPod,
            recoveredPID: pid
        )
        runningShims[Self.gatewayUID] = entry
        logger.info("PodRuntime: gateway shim reattached",
                    metadata: ["pid": "\(pid)", "ip": .string(gatewayIP)])
    }

    // MARK: - allocatePodIP / releasePodIP

    public func allocatePodIP(uid: String) async throws -> String {
        try FileManager.default.createDirectory(atPath: runDir, withIntermediateDirectories: true)
        return try allocateIP(uid: uid)
    }

    public func releasePodIP(ip: String) async {
        releaseIP(ip)
    }

    // MARK: - startPod

    public func startPod(pod: PodSpec) async throws -> PodRuntimeStatus {
        try FileManager.default.createDirectory(atPath: runDir, withIntermediateDirectories: true)

        // 起動中フラグをセット。getPodStatus が "Pending" を返すことで
        // 同一 Pod の二重起動を防ぐ。
        startingPods.insert(pod.uid)

        // pod.podIP が事前確保済みの場合はそれを使い、空の場合は新たに割り当てる。
        // PodController が Resolver に podIP を渡すため allocatePodIP を先に呼ぶ場合は
        // pod.podIP が非空で来る。
        let ip: String
        if pod.podIP.isEmpty {
            ip = try allocateIP(uid: pod.uid)
        } else {
            // allocatePodIP 呼び出し済みのため allocatedIPs に既に登録されている。
            ip = pod.podIP
        }
        let socketPath = "\(runDir)/\(pod.uid).sock"
        let pidFilePath = "\(runDir)/\(pod.uid).pid"

        logger.info("PodRuntime: starting pod", metadata: [
            "uid": .string(pod.uid),
            "ip": .string(ip),
            "socket": .string(socketPath),
            "mode": .string(inProcessMode ? "in-process" : "shim-spawn"),
        ])

        // --- M23 Stage B: in-process 経路 ---
        if inProcessMode {
            guard #available(macOS 26.0, *) else {
                startingPods.remove(pod.uid)
                releaseIP(ip)
                throw PodRuntimeError.shimLaunchFailed(uid: pod.uid, reason: "in-process mode requires macOS 26+")
            }
            let service: PodHost.PodShimService
            let serverTask: Task<Void, Never>
            let bootTime: Date
            do {
                (service, serverTask, bootTime) = try await bootInProcess(
                    uid: pod.uid, pod: pod, assignedIP: ip, socketPath: socketPath
                )
            } catch {
                startingPods.remove(pod.uid)
                releaseIP(ip)
                throw PodRuntimeError.shimLaunchFailed(uid: pod.uid, reason: "in-process boot: \(error)")
            }

            // メタデータは in-process でも persist する (recoverPods が gateway IP 等を拾えるよう
            // 後方互換。ただし VM はプロセス死で消えるため crash recovery 意味論は別: recoverPods 参照)。
            persistMeta(uid: pod.uid, ip: ip, socketPath: socketPath, pidFilePath: pidFilePath, pod: pod)

            let entry = ShimEntry(
                uid: pod.uid,
                process: Process(),
                socketPath: socketPath,
                pidFilePath: pidFilePath,
                assignedIP: ip,
                bootTime: bootTime,
                pod: pod,
                recoveredPID: nil,
                inProcessService: InProcessServiceBox(service),
                serverTask: serverTask
            )
            runningShims[pod.uid] = entry
            startingPods.remove(pod.uid)

            logger.info("PodRuntime: pod running (in-process)", metadata: [
                "uid": .string(pod.uid),
                "ip": .string(ip),
            ])
            return makeRunningStatus(pod: pod, ip: ip, bootTime: bootTime)
        }

        // shim spawn — 失敗時は必ず IP と startingPods を解放する
        let proc: Process
        do {
            proc = try spawnShim(uid: pod.uid, socketPath: socketPath, pidFilePath: pidFilePath)
        } catch {
            startingPods.remove(pod.uid)
            releaseIP(ip)
            throw PodRuntimeError.shimLaunchFailed(uid: pod.uid, reason: "spawn failed: \(error)")
        }

        // READY 待ち (30s)
        guard await waitForReady(process: proc, timeout: 30) else {
            proc.terminate()
            startingPods.remove(pod.uid)
            releaseIP(ip)
            throw PodRuntimeError.shimLaunchFailed(uid: pod.uid, reason: "READY timeout")
        }
        logger.info("PodRuntime: shim READY", metadata: ["uid": .string(pod.uid)])

        // CreatePod RPC
        let createResp: ShimV1_CreatePodResponse
        do {
            createResp = try await callCreatePod(
                socketPath: socketPath,
                pod: pod,
                assignedIP: ip
            )
        } catch {
            proc.terminate()
            startingPods.remove(pod.uid)
            releaseIP(ip)
            throw PodRuntimeError.shimLaunchFailed(uid: pod.uid, reason: "CreatePod RPC: \(error)")
        }

        let bootTime = Date(timeIntervalSince1970: TimeInterval(createResp.bootTime))

        // メタデータ永続化
        persistMeta(uid: pod.uid, ip: ip, socketPath: socketPath, pidFilePath: pidFilePath, pod: pod)

        let entry = ShimEntry(
            uid: pod.uid,
            process: proc,
            socketPath: socketPath,
            pidFilePath: pidFilePath,
            assignedIP: ip,
            bootTime: bootTime,
            pod: pod,
            recoveredPID: nil
        )
        runningShims[pod.uid] = entry
        startingPods.remove(pod.uid)

        logger.info("PodRuntime: pod running", metadata: [
            "uid": .string(pod.uid),
            "ip": .string(ip),
            "boot_time": .string("\(createResp.bootTime)"),
        ])

        return makeRunningStatus(pod: pod, ip: ip, bootTime: bootTime)
    }

    // MARK: - stopPod

    public func stopPod(uid: String, gracePeriod: Duration) async throws {
        guard let entry = runningShims[uid] else {
            throw PodRuntimeError.podNotFound(uid: uid)
        }

        logger.info("PodRuntime: stopping pod", metadata: [
            "uid": .string(uid),
            "grace": .string("\(gracePeriod)"),
            "mode": .string(entry.isInProcess ? "in-process" : "shim-spawn"),
        ])

        let graceSeconds = UInt32((gracePeriod.components.seconds).clamped(to: 0...3600))

        // --- M23 Stage B: in-process 経路 ---
        if entry.isInProcess {
            // 明示停止フラグ: onPodExited による restart 誤発火を防ぐ。
            stoppingPods.insert(uid)
            defer { stoppingPods.remove(uid) }

            if #available(macOS 26.0, *), let svc = entry.inProcessService?.serviceIfAvailable {
                // VM → network の順序厳守。requestStop が VM を止める (注入経路なので ref は CFRelease しない)。
                await svc.requestStop(gracePeriodSeconds: graceSeconds)
            }
            // Exec loopback server を停止する。
            entry.serverTask?.cancel()
            cleanup(entry: entry)
            return
        }

        // StopPod RPC (best-effort)
        do {
            var req = ShimV1_StopPodRequest()
            req.gracePeriodSeconds = graceSeconds
            _ = try await callStopPod(socketPath: entry.socketPath, request: req)
        } catch {
            logger.warning("PodRuntime: StopPod RPC failed, falling back to SIGTERM",
                           metadata: ["uid": .string(uid), "error": "\(error)"])
        }

        // grace 待ち → SIGKILL
        let graceNanos = UInt64(graceSeconds) * 1_000_000_000
        try? await Task.sleep(nanoseconds: graceNanos + 500_000_000)
        if entry.isAlive {
            logger.info("PodRuntime: grace expired, sending SIGKILL", metadata: ["uid": .string(uid)])
            entry.process.terminate()
        }

        cleanup(entry: entry)

        // blob GC: 起動中 Pod がない場合に best-effort で孤立 blob を一掃する。
        // 失敗は warning のみ — Pod 削除自体は成功扱い。
        // M9 候補: imageGCHigh/Low 相当の閾値方式への移行。
        if startingPods.isEmpty {
            await performBlobGC()
        }
    }

    // MARK: - getPodStatus

    public func getPodStatus(uid: String) async throws -> PodRuntimeStatus? {
        // startPod が進行中の場合は "Pending" を返して PodController の二重起動を防ぐ
        if startingPods.contains(uid) {
            return PodRuntimeStatus(podUID: uid, phase: "Pending", containerStatuses: [])
        }

        guard let entry = runningShims[uid] else {
            // run-dir からメタデータを読んで再接続を試みる
            return try await tryRecover(uid: uid)
        }

        guard entry.isAlive else {
            // 再起動が進行中(backoff 待機 or VM 再スポーン中)なら CrashLoopBackOff 状態を返す。
            // ここで終端処理 / cleanup に落とすと backoff 待機中に Pod が消える。
            // K8s では CrashLoopBackOff の Pod は phase=Running のまま・container は not-ready で
            // restartCount が増加する。restartCount / lastState を載せた状態を返すことで
            // PodController がそれを K8s に PUT し、kubectl から観測できる。
            // (backoff ウィンドウは 10〜300s と長いので確実に PUT される。)
            if restartingPods.contains(uid) {
                return makeBackoffStatus(entry: entry)
            }
            // shim プロセスが終了した。exit code を取得する。
            // シムは終了直前にコンテナ代表 exit code を <socket>.exit へ書く。
            // シムプロセス自身の終了コードは常に 0 なのでファイルを優先して読む。
            // (recoverPods 由来でも waitpid 不可だがファイルは残るので拾える)
            let exitCode: Int32
            if entry.isInProcess, let code = inProcessExitCodes[uid] {
                // in-process: VM 終了時に onPodExited で受け取った代表 exit code をメモリから取る。
                exitCode = code
            } else if let code = readShimExitCode(socketPath: entry.socketPath) {
                exitCode = code
            } else if entry.recoveredPID != nil {
                // ファイルが無く再接続由来 → 不明なので正常終了扱い
                exitCode = 0
            } else if entry.isInProcess {
                // in-process でファイルも無い → 不明なので正常終了扱い
                exitCode = 0
            } else {
                exitCode = entry.process.terminationStatus
            }
            logger.info("PodRuntime: pod exited",
                        metadata: ["uid": .string(uid), "exit_code": "\(exitCode)",
                                   "mode": .string(entry.isInProcess ? "in-process" : "shim-spawn")])

            // restartPolicy に応じて再起動するか終端状態を返すか判断する
            let shouldRestart: Bool
            switch entry.pod.restartPolicy {
            case .always:
                shouldRestart = true
            case .onFailure:
                shouldRestart = exitCode != 0
            case .never:
                shouldRestart = false
            }

            if shouldRestart && !restartingPods.contains(uid) {
                logger.info("PodRuntime: shim exited, scheduling restart",
                            metadata: ["uid": .string(uid),
                                       "restartPolicy": .string(entry.pod.restartPolicy.rawValue)])
                // lastState として前インスタンスの終了情報を entry に記録しておく
                var mutableEntry = entry
                mutableEntry.lastExitCode = exitCode
                mutableEntry.lastFinishedAt = Date()
                runningShims[uid] = mutableEntry
                // triggerRestart は restartCount/backoff を自分で管理する(restartCount を +1 する)
                await triggerRestart(uid: uid)
                // restartCount を反映した entry で CrashLoopBackOff 状態を返す
                let updated = runningShims[uid] ?? mutableEntry
                return makeBackoffStatus(entry: updated)
            }

            let finalPhase = exitCode == 0 ? "Succeeded" : "Failed"
            let finalStatus = makeFinalStatus(pod: entry.pod, ip: entry.assignedIP,
                                              bootTime: entry.bootTime, phase: finalPhase,
                                              exitCode: exitCode)
            cleanup(entry: entry)
            return finalStatus
        }

        // 生存中の status 取得。in-process はサービス直呼び、shim-spawn は UDS gRPC。
        let statusResp: ShimV1_StatusResponse?
        if entry.isInProcess {
            if #available(macOS 26.0, *), let svc = entry.inProcessService?.serviceIfAvailable {
                statusResp = svc.statusCore()
            } else {
                statusResp = nil
            }
        } else {
            statusResp = await callStatus(socketPath: entry.socketPath)
        }
        guard let statusResp else { return nil }

        return statusFromResponse(statusResp, pod: entry.pod, ip: entry.assignedIP,
                                  bootTime: entry.bootTime, restartCount: Int32(entry.restartCount),
                                  lastExitCode: entry.lastExitCode, lastFinishedAt: entry.lastFinishedAt)
    }

    // MARK: - stopAllPods

    public func stopAllPods(gracePeriodSeconds: UInt32) async {
        let uids = Array(runningShims.keys)

        if !uids.isEmpty {
            logger.info("PodRuntime: stopping all pods on shutdown",
                        metadata: ["count": .stringConvertible(uids.count)])

            // 各 Pod を並行して停止する。
            // StopPod RPC → grace 待機 → SIGTERM。SIGKILL は vmnet リークを起こすため使わない。
            let capturedLogger = logger
            await withTaskGroup(of: Void.self) { group in
                for uid in uids {
                    group.addTask {
                        do {
                            try await self.stopPod(uid: uid, gracePeriod: .seconds(Int64(gracePeriodSeconds)))
                        } catch {
                            capturedLogger.warning("PodRuntime: stopAllPods: stopPod failed",
                                                   metadata: ["uid": .string(uid), "error": "\(error)"])
                        }
                    }
                }
                await group.waitForAll()
            }
            logger.info("PodRuntime: all pods stopped")
        }

        // M23 Stage B: 全 pod VM stop 完了後に、クラスタ所有 vmnet network を 1 回だけ解放する。
        // (VM → network の順序厳守。各 pod は注入経路なので ref を CFRelease していない。)
        releaseClusterNetwork()

        // M23 CP 収束修正: 全 pod VM stop / network 解放後に loopback 専用 ELG を解放する。
        shutdownLoopbackELG()
    }

    /// クラスタ所有 vmnet network を 1 回だけ解放する (二重解放ガード)。
    private func releaseClusterNetwork() {
        guard inProcessMode, !networkReleased else { return }
        networkReleased = true
        if #available(macOS 26.0, *), let owner = networkOwnerBox as? VmnetNetworkOwner {
            logger.info("PodRuntime: releasing cluster vmnet network (once)")
            owner.release()
        }
        networkOwnerBox = nil
    }

    // MARK: - recoverPods

    public func recoverPods() async throws -> [PodRuntimeStatus] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: runDir) else { return [] }

        // --- M23 Stage B: in-process モードの crash recovery 意味論 ---
        // in-process では pod VM が run-node プロセスと運命を共にするため、
        // プロセス再起動後に生存 pod は存在しない (shim 再接続は無い)。
        // 残った *.meta / *.sock / *.exit は孤児なので一掃し、空を返す。
        // PodController は desired state (apiserver の Pod) から全 pod を作り直す。
        if inProcessMode {
            if let contents = try? fm.contentsOfDirectory(atPath: runDir) {
                for file in contents
                where file.hasSuffix(".meta") || file.hasSuffix(".sock") || file.hasSuffix(".exit")
                    || file.hasSuffix(".pid") || file.hasSuffix(".ready") {
                    try? fm.removeItem(atPath: "\(runDir)/\(file)")
                }
            }
            logger.info("PodRuntime: in-process mode — no pod reattach; pods will be recreated from desired state")
            return []
        }

        var recovered: [PodRuntimeStatus] = []

        // run-dir の *.meta ファイルを走査
        guard let contents = try? fm.contentsOfDirectory(atPath: runDir) else { return [] }
        for file in contents where file.hasSuffix(".meta") {
            let metaPath = "\(runDir)/\(file)"
            guard let meta = readMeta(path: metaPath) else { continue }

            let uid = meta.uid

            // PID が生存しているか確認
            guard let pidStr = try? String(contentsOfFile: meta.pidFilePath, encoding: .utf8),
                  let pid = Int32(pidStr.trimmingCharacters(in: .whitespacesAndNewlines)),
                  kill(pid, 0) == 0
            else {
                // シムが死んでいる。restartPolicy が再起動ありなら CrashLoopBackOff の
                // backoff 待機中(シムは毎クラッシュで exit する)の可能性が高い。
                // meta を消さず restartCount/backoff を保って entry を復元し、再起動ループに戻す。
                // (消すと PodController が新規 startPod 扱いして restartCount が 0 に戻ってしまう。)
                if meta.pod.restartPolicy != .never {
                    allocatedIPs.insert(meta.ip)
                    // process は never-run の Process() (isAlive=false)。直後に triggerRestart で
                    // restartingPods に入るため、getPodStatus は makeBackoffStatus を返し
                    // process.terminationStatus に触れない(performRestart も isAlive=false で skip)。
                    let entry = ShimEntry(
                        uid: uid,
                        process: Process(),
                        socketPath: meta.socketPath,
                        pidFilePath: meta.pidFilePath,
                        assignedIP: meta.ip,
                        bootTime: Date(),
                        pod: meta.pod,
                        recoveredPID: nil,
                        restartCount: meta.restartCount,
                        backoffSeconds: meta.backoffSeconds,
                        lastExitCode: meta.lastExitCode,
                        lastFinishedAt: meta.lastFinishedAt
                    )
                    runningShims[uid] = entry
                    logger.info("PodRuntime: recovered crash-looping pod (shim dead) — resuming restart",
                                metadata: ["uid": .string(uid),
                                           "restart_count": .stringConvertible(meta.restartCount)])
                    // restartCount を保ったまま再起動をスケジュールする。
                    await triggerRestart(uid: uid)
                    // ゲートウェイ擬似 Pod は apiserver に status を報告しない。
                    if uid != Self.gatewayUID {
                        recovered.append(makeBackoffStatus(entry: runningShims[uid] ?? entry))
                    }
                    continue
                }
                logger.info("PodRuntime: stale shim (pid dead)", metadata: ["uid": .string(uid)])
                try? fm.removeItem(atPath: metaPath)
                continue
            }

            // Status RPC を試みる
            guard let statusResp = await callStatus(socketPath: meta.socketPath) else {
                logger.warning("PodRuntime: shim alive but Status RPC failed",
                               metadata: ["uid": .string(uid)])
                continue
            }

            // IP を再登録
            allocatedIPs.insert(meta.ip)

            let bootTime = Date(timeIntervalSince1970: TimeInterval(statusResp.bootTime))
            // recoverPods では Process を再スポーンしない。
            // dummyProc は isRunning=false なので isAlive では recoveredPID で確認する。
            let dummyProc = Process()
            let entry = ShimEntry(
                uid: uid,
                process: dummyProc,
                socketPath: meta.socketPath,
                pidFilePath: meta.pidFilePath,
                assignedIP: meta.ip,
                bootTime: bootTime,
                pod: meta.pod,
                recoveredPID: pid,
                restartCount: meta.restartCount,
                backoffSeconds: meta.backoffSeconds,
                lastExitCode: meta.lastExitCode,
                lastFinishedAt: meta.lastFinishedAt
            )
            runningShims[uid] = entry

            // ゲートウェイ擬似 Pod は apiserver に status を報告しない。
            // runningShims への登録は行い、GatewayVM が socketPath 経由で Exec RPC を使えるようにする。
            guard uid != Self.gatewayUID else {
                logger.info("PodRuntime: recovered gateway shim", metadata: ["ip": .string(meta.ip)])
                continue
            }

            let status = statusFromResponse(
                statusResp, pod: meta.pod, ip: meta.ip, bootTime: bootTime,
                restartCount: Int32(meta.restartCount),
                lastExitCode: meta.lastExitCode, lastFinishedAt: meta.lastFinishedAt)
            recovered.append(status)

            logger.info("PodRuntime: recovered pod", metadata: [
                "uid": .string(uid),
                "ip": .string(meta.ip),
            ])
        }

        return recovered
    }

    // MARK: - M23 Stage B: in-process pod 起動

    /// in-process モードで 1 pod の VM を起動する。
    /// - クラスタ所有 vmnet ref を注入した PodShimService を生成
    /// - socketPath 上に Exec loopback gRPC server を立てる (GatewayVM / KubeletServer の Exec 経路温存)
    /// - createPodCore を直接 await 呼びして VM をブート
    /// 戻り値: (service, serverTask, bootTime)
    @available(macOS 26.0, *)
    private func bootInProcess(
        uid: String, pod: PodSpec, assignedIP: String, socketPath: String
    ) async throws -> (PodHost.PodShimService, Task<Void, Never>, Date) {
        let owner = try ensureNetworkOwner()
        let refBox = owner.makeRefBox()

        // onPodExited: VM 内 app コンテナが全終了 (自然終了/crash) したとき呼ばれる。
        // 明示停止 (stoppingPods) でなければ exitCallback 経由で reconcile → restart 判定に回す。
        let weakSelf = self
        let service = PodHost.PodShimService(
            podUID: uid,
            socketPath: socketPath,
            logger: logger,
            injectedVmnetSource: .injected(
                ref: refBox,
                subnet: owner.actualSubnet,
                gateway: owner.actualGateway
            ),
            inProcess: true,
            onPodExited: { code in
                Task { await weakSelf.handleInProcessExit(uid: uid, exitCode: code) }
            }
        )

        // Exec loopback gRPC server。socketPath を listen し、GatewayVM/KubeletServer の
        // 既存 UDS gRPC client (Exec/Status/...) をそのまま受ける。
        // M23 CP 収束修正: singleton ELG を奪わないよう loopback 専用 ELG に載せる。
        if loopbackELGBox == nil { _ = loopbackEventLoopGroup() }  // 生成を保証
        let serverELG = loopbackELGBox!
        try? FileManager.default.removeItem(atPath: socketPath)
        let capturedLogger = logger
        let serverTask = Task<Void, Never> {
            let server = GRPCServer(
                transport: .http2NIOPosix(
                    address: .unixDomainSocket(path: socketPath),
                    transportSecurity: .plaintext,
                    eventLoopGroup: serverELG
                ),
                services: [service]
            )
            do {
                try await server.serve()
            } catch {
                if !Task.isCancelled {
                    capturedLogger.warning("PodRuntime: in-process loopback server stopped",
                                           metadata: ["uid": .string(uid), "error": "\(error)"])
                }
            }
        }

        // CreatePod 直呼び (loopback を経由せずプロセス内で VM をブート)
        let req = makeCreatePodRequest(pod: pod, assignedIP: assignedIP)
        let resp = try await service.createPodCore(request: req)
        let bootTime = Date(timeIntervalSince1970: TimeInterval(resp.bootTime))
        return (service, serverTask, bootTime)
    }

    /// in-process pod が自然終了/crash したときに呼ばれる (onPodExited → ここ)。
    /// 明示停止中は無視。それ以外は restartPolicy 判定 → restart or 終端を exitCallback 経由で反映する。
    private func handleInProcessExit(uid: String, exitCode: Int32) async {
        // 明示停止中なら何もしない (stopPod が後始末する)。
        guard !stoppingPods.contains(uid) else { return }
        guard let entry = runningShims[uid] else { return }

        inProcessExitCodes[uid] = exitCode
        logger.info("PodRuntime: in-process pod exited",
                    metadata: ["uid": .string(uid), "exit_code": "\(exitCode)"])

        // restartPolicy 判定
        let shouldRestart: Bool
        switch entry.pod.restartPolicy {
        case .always:    shouldRestart = true
        case .onFailure: shouldRestart = exitCode != 0
        case .never:     shouldRestart = false
        }

        if shouldRestart && !restartingPods.contains(uid) {
            var mutableEntry = entry
            mutableEntry.lastExitCode = exitCode
            mutableEntry.lastFinishedAt = Date()
            runningShims[uid] = mutableEntry
            await triggerRestart(uid: uid)
        }
        // PodController に状態変化を通知 (Succeeded/Failed/backoff の再評価)
        await exitCallback?(uid)
    }

    // MARK: - Private: shim spawn

    private func spawnShim(uid: String, socketPath: String, pidFilePath: String) throws -> Process {
        try? FileManager.default.removeItem(atPath: socketPath)

        // shim の stdout を Pipe でなくファイルに向ける。
        // Pipe だと kanata kill -9 時に reader(kanata)が消えて Pipe 読み口が閉じ、
        // shim が stdout に書くと SIGPIPE でプロセスが死ぬ。
        // ファイルならその経路が断たれる。kanata 再起動後も同ファイルを読み直せる。
        let readyFilePath = "\(runDir)/\(uid).ready"
        try? FileManager.default.removeItem(atPath: readyFilePath)
        FileManager.default.createFile(atPath: readyFilePath, contents: nil)
        guard let readyFH = FileHandle(forWritingAtPath: readyFilePath) else {
            throw PodRuntimeError.shimLaunchFailed(uid: uid, reason: "cannot open ready-file: \(readyFilePath)")
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: shimBinary)
        proc.arguments = [
            "--socket-path", socketPath,
            "--pod-uid", uid,
            "--pid-file", pidFilePath,
        ]
        proc.standardOutput = readyFH
        proc.standardError = FileHandle.standardError

        // shim が自然終了 (restartPolicy: Never で全コンテナ完了) したとき
        // PodController に通知して Succeeded/Failed へ遷移させる。
        // terminationHandler は任意スレッドから呼ばれるが Swift actor が serialization する。
        let capturedCallback = exitCallback
        proc.terminationHandler = { [capturedCallback] _ in
            guard let cb = capturedCallback else { return }
            Task { await cb(uid) }
        }

        try proc.run()
        // readyFH を proc に関連付けて lifetime を保持(子が書き込み中に GC されないよう)
        objc_setAssociatedObject(proc, &AssocKey.readyFile, readyFH, .OBJC_ASSOCIATION_RETAIN)
        // パス文字列も保持して waitForReady がポーリングで参照できるようにする
        objc_setAssociatedObject(proc, &AssocKey.readyFilePath, readyFilePath as NSString, .OBJC_ASSOCIATION_RETAIN)
        logger.debug("shim spawned", metadata: [
            "pid": "\(proc.processIdentifier)",
            "uid": .string(uid),
            "ready_file": .string(readyFilePath),
        ])
        return proc
    }

    private func waitForReady(process: Process, timeout: TimeInterval) async -> Bool {
        // ready-file のパスを AssocKey から取得してポーリングする。
        // Pipe と異なりファイルは kanata kill -9 後も kanata が死んでも読み続けられる。
        guard let readyFilePath = objc_getAssociatedObject(process, &AssocKey.readyFilePath) as? NSString else {
            return false
        }
        let path = readyFilePath as String
        let deadline = Date().addingTimeInterval(timeout)
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                guard let readFH = FileHandle(forReadingAtPath: path) else { return false }
                defer { try? readFH.close() }
                var buf = ""
                while true {
                    let data = readFH.availableData
                    if !data.isEmpty {
                        buf += String(data: data, encoding: .utf8) ?? ""
                        for line in buf.components(separatedBy: "\n") {
                            if line.hasPrefix("READY:") { return true }
                        }
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    if Task.isCancelled { return false }
                    if !process.isRunning { return false }
                }
            }
            group.addTask {
                let remaining = deadline.timeIntervalSinceNow
                if remaining > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                }
                return false
            }
            var result = false
            for await value in group {
                result = value
                group.cancelAll()
                break
            }
            return result
        }
    }

    // MARK: - Private: gRPC calls

    /// CreatePod RPC リクエストを構築する。shim spawn 経路と in-process 経路で共有する。
    private func makeCreatePodRequest(pod: PodSpec, assignedIP: String) -> ShimV1_CreatePodRequest {
        var req = ShimV1_CreatePodRequest()
        req.podUID = pod.uid
        req.podName = pod.name
        req.namespace = pod.namespace
        req.assignedIP = assignedIP
        req.netdService = netdService
        req.kernelPath = pod.kernelPathOverride ?? kernelPath
        req.artifactsDir = artifactsDir
        req.probeBinDir = probeBinDir

        func toShimSpec(_ c: ContainerSpec) -> ShimV1_ContainerSpec {
            var spec = ShimV1_ContainerSpec()
            spec.id = c.name
            spec.image = c.image
            spec.command = c.command
            spec.args = c.args
            spec.env = c.env.map { "\($0.key)=\($0.value)" }
            spec.cpuMilli = Int64(pod.cpus) * 1000
            spec.memoryBytes = pod.memoryBytes
            spec.volumeMounts = c.volumeMounts.map { vm in
                var m = ShimV1_VolumeMount()
                m.name = vm.volumeName
                m.mountPath = vm.mountPath
                m.readOnly = vm.readOnly
                return m
            }
            return spec
        }

        req.initContainers = pod.initContainers.map(toShimSpec)
        req.containers = pod.containers.map(toShimSpec)
        req.volumes = pod.volumes.map { v in
            var vs = ShimV1_VolumeSpec()
            vs.name = v.name
            vs.hostPath = v.hostPath
            vs.readOnly = v.readOnly
            return vs
        }
        req.runDir = runDir

        var shimDNS = ShimV1_DNSConfig()
        shimDNS.policy = pod.dnsPolicy.rawValue
        shimDNS.nameservers = pod.dnsConfig.nameservers
        shimDNS.searches = pod.dnsConfig.searches
        shimDNS.options = pod.dnsConfig.options
        shimDNS.clusterDNS = clusterDNS
        shimDNS.clusterDomain = clusterDomain
        req.dnsConfig = shimDNS
        return req
    }

    private func callCreatePod(
        socketPath: String,
        pod: PodSpec,
        assignedIP: String
    ) async throws -> ShimV1_CreatePodResponse {
        let req = makeCreatePodRequest(pod: pod, assignedIP: assignedIP)
        return try await withGRPCClient(
            transport: .http2NIOPosix(
                target: .unixDomainSocket(path: socketPath),
                transportSecurity: .plaintext
            )
        ) { grpcClient in
            let client = PodShim.Client(wrapping: grpcClient)
            var opts = GRPCCore.CallOptions.defaults
            opts.timeout = .seconds(300)
            return try await client.createPod(req, options: opts)
        }
    }

    private func callStopPod(
        socketPath: String,
        request: ShimV1_StopPodRequest
    ) async throws -> ShimV1_StopPodResponse {
        try await withGRPCClient(
            transport: .http2NIOPosix(
                target: .unixDomainSocket(path: socketPath),
                transportSecurity: .plaintext
            )
        ) { grpcClient in
            let client = PodShim.Client(wrapping: grpcClient)
            return try await client.stopPod(request)
        }
    }

    private func callStatus(socketPath: String) async -> ShimV1_StatusResponse? {
        do {
            return try await withGRPCClient(
                transport: .http2NIOPosix(
                    target: .unixDomainSocket(path: socketPath),
                    transportSecurity: .plaintext
                )
            ) { grpcClient in
                let client = PodShim.Client(wrapping: grpcClient)
                return try await client.status()
            }
        } catch {
            logger.debug("Status RPC failed", metadata: ["socket": .string(socketPath), "error": "\(error)"])
            return nil
        }
    }

    // MARK: - Internal: テスト用

    /// recoverPods 後に allocatedIPs が正しく再構築されているかテストで確認するためのアクセサ。
    internal var allocatedIPsForTesting: Set<String> { allocatedIPs }

    /// cleanup() の rootfs 削除スコープを検証するテスト用フック。
    /// 本番コードでは cleanup(entry:) を経由するため、このメソッドは直接呼ばない。
    internal func cleanupForTesting(uid: String, pod: PodSpec, socketPath: String, pidFilePath: String) {
        let dummyEntry = ShimEntry(
            uid: uid,
            process: Process(),
            socketPath: socketPath,
            pidFilePath: pidFilePath,
            assignedIP: "",
            bootTime: Date(),
            pod: pod,
            recoveredPID: nil
        )
        cleanup(entry: dummyEntry)
    }

    // MARK: - Private: IP management

    private func allocateIP(uid: String) throws -> String {
        let parts = podSubnet.components(separatedBy: ".")
        guard parts.count == 4 else {
            throw PodRuntimeError.ipAllocationFailed(uid: uid)
        }
        let prefix = parts.prefix(3).joined(separator: ".")
        // .1=host bridge, .2=apiserver, .3=etcd, .4=coreDNS, .5=gateway VM を予約し、
        // .6〜.254 を Pod に割り当てる
        for i in 6...254 {
            let candidate = "\(prefix).\(i)"
            if !allocatedIPs.contains(candidate) {
                allocatedIPs.insert(candidate)
                return candidate
            }
        }
        throw PodRuntimeError.ipAllocationFailed(uid: uid)
    }

    private func releaseIP(_ ip: String) {
        allocatedIPs.remove(ip)
    }

    // MARK: - Private: metadata persistence

    private func persistMeta(uid: String, ip: String, socketPath: String, pidFilePath: String, pod: PodSpec,
                             restartCount: Int = 0, backoffSeconds: Double = 10.0,
                             lastExitCode: Int32? = nil, lastFinishedAt: Date? = nil) {
        let metaPath = "\(runDir)/\(uid).meta"

        func toContainerJSON(_ c: ContainerSpec) -> [String: Any] {
            let vmJSON: [[String: Any]] = c.volumeMounts.map { vm in
                ["volumeName": vm.volumeName, "mountPath": vm.mountPath, "readOnly": vm.readOnly]
            }
            return [
                "name": c.name,
                "image": c.image,
                "command": c.command,
                "args": c.args,
                "env": c.env.map { "\($0.key)=\($0.value)" },
                "volumeMounts": vmJSON,
            ] as [String: Any]
        }

        let volumesJSON: [[String: Any]] = pod.volumes.map { v in
            ["name": v.name, "hostPath": v.hostPath, "readOnly": v.readOnly]
        }
        var dict: [String: Any] = [
            "uid": uid,
            "namespace": pod.namespace,
            "name": pod.name,
            "ip": ip,
            "socketPath": socketPath,
            "pidFilePath": pidFilePath,
            "initContainers": pod.initContainers.map(toContainerJSON),
            "containers": pod.containers.map(toContainerJSON),
            "volumes": volumesJSON,
            "restartPolicy": pod.restartPolicy.rawValue,
            // 再起動状態。kanata 再起動をまたいで CrashLoopBackOff の restartCount/backoff を保つ。
            "restartCount": restartCount,
            "backoffSeconds": backoffSeconds,
        ]
        if let lastExitCode { dict["lastExitCode"] = Int(lastExitCode) }
        if let lastFinishedAt { dict["lastFinishedAt"] = lastFinishedAt.timeIntervalSince1970 }
        if let kpo = pod.kernelPathOverride { dict["kernelPathOverride"] = kpo }
        if let data = try? JSONSerialization.data(withJSONObject: dict) {
            try? data.write(to: URL(fileURLWithPath: metaPath))
        }
    }

    private struct ShimMeta {
        let uid: String
        let ip: String
        let socketPath: String
        let pidFilePath: String
        let pod: PodSpec
        let restartCount: Int
        let backoffSeconds: Double
        let lastExitCode: Int32?
        let lastFinishedAt: Date?
    }

    private func readMeta(path: String) -> ShimMeta? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let uid = dict["uid"] as? String,
              let ip = dict["ip"] as? String,
              let socketPath = dict["socketPath"] as? String,
              let pidFilePath = dict["pidFilePath"] as? String
        else { return nil }

        let namespace = dict["namespace"] as? String ?? "default"
        let name = dict["name"] as? String ?? uid

        func parseContainerSpec(_ raw: [[String: Any]]) -> [ContainerSpec] {
            raw.compactMap { c -> ContainerSpec? in
                guard let cname = c["name"] as? String,
                      let image = c["image"] as? String
                else { return nil }
                let command = c["command"] as? [String] ?? []
                let args = c["args"] as? [String] ?? []
                let envPairs = c["env"] as? [String] ?? []
                let env = Dictionary(uniqueKeysWithValues: envPairs.compactMap { pair -> (String, String)? in
                    let parts = pair.split(separator: "=", maxSplits: 1)
                    guard parts.count == 2 else { return nil }
                    return (String(parts[0]), String(parts[1]))
                })
                let vmRaw = c["volumeMounts"] as? [[String: Any]] ?? []
                let volumeMounts = vmRaw.compactMap { vm -> ContainerVolumeMount? in
                    guard let vn = vm["volumeName"] as? String,
                          let mp = vm["mountPath"] as? String
                    else { return nil }
                    return ContainerVolumeMount(
                        volumeName: vn,
                        mountPath: mp,
                        readOnly: vm["readOnly"] as? Bool ?? false
                    )
                }
                return ContainerSpec(
                    name: cname, image: image, command: command, args: args,
                    env: env, volumeMounts: volumeMounts
                )
            }
        }

        let initContainers = parseContainerSpec(dict["initContainers"] as? [[String: Any]] ?? [])
        let containers = parseContainerSpec(dict["containers"] as? [[String: Any]] ?? [])

        let volumes: [VolumeSpec] = (dict["volumes"] as? [[String: Any]] ?? []).compactMap { v in
            guard let vname = v["name"] as? String,
                  let hp = v["hostPath"] as? String
            else { return nil }
            return VolumeSpec(name: vname, hostPath: hp, readOnly: v["readOnly"] as? Bool ?? false)
        }

        let restartPolicy: RestartPolicy
        switch dict["restartPolicy"] as? String ?? "Always" {
        case "OnFailure": restartPolicy = .onFailure
        case "Never":     restartPolicy = .never
        default:          restartPolicy = .always
        }

        let kernelPathOverride = dict["kernelPathOverride"] as? String

        let pod = PodSpec(
            uid: uid, namespace: namespace, name: name,
            initContainers: initContainers, containers: containers, volumes: volumes,
            restartPolicy: restartPolicy,
            kernelPathOverride: kernelPathOverride
        )
        let restartCount = dict["restartCount"] as? Int ?? 0
        let backoffSeconds = dict["backoffSeconds"] as? Double ?? 10.0
        let lastExitCode = (dict["lastExitCode"] as? Int).map { Int32($0) }
        let lastFinishedAt = (dict["lastFinishedAt"] as? Double).map { Date(timeIntervalSince1970: $0) }

        return ShimMeta(uid: uid, ip: ip, socketPath: socketPath, pidFilePath: pidFilePath, pod: pod,
                        restartCount: restartCount, backoffSeconds: backoffSeconds,
                        lastExitCode: lastExitCode, lastFinishedAt: lastFinishedAt)
    }

    // MARK: - Private: status helpers

    private func makeFinalStatus(
        pod: PodSpec, ip: String, bootTime: Date, phase: String, exitCode: Int32
    ) -> PodRuntimeStatus {
        func makeTerminated(_ c: ContainerSpec) -> ContainerRuntimeStatus {
            ContainerRuntimeStatus(
                name: c.name,
                ready: false,
                image: c.image,
                imageID: "\(c.image)@sha256:kanata",
                containerID: "kanata://\(pod.uid)/\(c.name)",
                startedAt: bootTime
            )
        }
        return PodRuntimeStatus(
            podUID: pod.uid,
            phase: phase,
            podIP: ip,
            containerStatuses: pod.containers.map(makeTerminated),
            initContainerStatuses: pod.initContainers.map(makeTerminated),
            startTime: bootTime
        )
    }

    private func makeRunningStatus(pod: PodSpec, ip: String, bootTime: Date,
                                   restartCount: Int32 = 0) -> PodRuntimeStatus {
        PodRuntimeStatus(
            podUID: pod.uid,
            phase: "Running",
            podIP: ip,
            containerStatuses: pod.containers.map { c in
                ContainerRuntimeStatus(
                    name: c.name,
                    ready: true,
                    restartCount: restartCount,
                    image: c.image,
                    imageID: "\(c.image)@sha256:kanata",
                    containerID: "kanata://\(pod.uid)/\(c.name)",
                    startedAt: bootTime
                )
            },
            // init コンテナは Running 時点で全て terminated 済み
            initContainerStatuses: pod.initContainers.map { c in
                ContainerRuntimeStatus(
                    name: c.name,
                    ready: false,
                    image: c.image,
                    imageID: "\(c.image)@sha256:kanata",
                    containerID: "kanata://\(pod.uid)/\(c.name)",
                    startedAt: bootTime
                )
            },
            startTime: bootTime
        )
    }

    /// CrashLoopBackOff 中(backoff 待機 / VM 再スポーン中)の Pod 状態。
    /// K8s 同様 phase は Running のまま、container は not-ready、restartCount が増加し、
    /// lastState.terminated に前インスタンスの終了情報を載せる。
    private func makeBackoffStatus(entry: ShimEntry) -> PodRuntimeStatus {
        let pod = entry.pod
        func waitingStatus(_ c: ContainerSpec) -> ContainerRuntimeStatus {
            ContainerRuntimeStatus(
                name: c.name,
                ready: false,
                restartCount: Int32(entry.restartCount),
                image: c.image,
                imageID: "\(c.image)@sha256:kanata",
                containerID: "kanata://\(pod.uid)/\(c.name)",
                startedAt: nil,
                lastExitCode: entry.lastExitCode,
                lastFinishedAt: entry.lastFinishedAt
            )
        }
        return PodRuntimeStatus(
            podUID: pod.uid,
            phase: "Running",
            podIP: entry.assignedIP,
            containerStatuses: pod.containers.map(waitingStatus),
            initContainerStatuses: pod.initContainers.map { c in
                ContainerRuntimeStatus(
                    name: c.name,
                    ready: false,
                    image: c.image,
                    imageID: "\(c.image)@sha256:kanata",
                    containerID: "kanata://\(pod.uid)/\(c.name)",
                    startedAt: nil
                )
            },
            startTime: entry.bootTime
        )
    }

    private func statusFromResponse(
        _ resp: ShimV1_StatusResponse,
        pod: PodSpec,
        ip: String,
        bootTime: Date,
        restartCount: Int32 = 0,
        lastExitCode: Int32? = nil,
        lastFinishedAt: Date? = nil
    ) -> PodRuntimeStatus {
        let phase: String
        switch resp.vmState {
        case "running": phase = "Running"
        case "stopped": phase = "Succeeded"
        default: phase = "Pending"
        }

        // shim の ContainerStatus を init / app に振り分ける
        let initNames = Set(pod.initContainers.map(\.name))
        let appNames = Set(pod.containers.map(\.name))

        func toRuntimeStatus(_ cs: ShimV1_ContainerStatus) -> ContainerRuntimeStatus {
            let ready = cs.state == "running"
            let allSpecs = pod.initContainers + pod.containers
            let image = allSpecs.first(where: { $0.name == cs.id })?.image ?? ""
            return ContainerRuntimeStatus(
                name: cs.id,
                ready: ready,
                restartCount: restartCount,
                image: image,
                imageID: image.isEmpty ? "" : "\(image)@sha256:kanata",
                containerID: "kanata://\(pod.uid)/\(cs.id)",
                startedAt: ready ? bootTime : nil,
                lastExitCode: lastExitCode,
                lastFinishedAt: lastFinishedAt
            )
        }

        let respInitStatuses = resp.containers.filter { initNames.contains($0.id) }.map(toRuntimeStatus)
        let respAppStatuses  = resp.containers.filter { appNames.contains($0.id)  }.map(toRuntimeStatus)

        // shim から情報が来ていない場合はフォールバック
        let fallback = makeRunningStatus(pod: pod, ip: ip, bootTime: bootTime, restartCount: restartCount)

        return PodRuntimeStatus(
            podUID: pod.uid,
            phase: phase,
            podIP: ip,
            containerStatuses: respAppStatuses.isEmpty ? fallback.containerStatuses : respAppStatuses,
            initContainerStatuses: respInitStatuses.isEmpty ? fallback.initContainerStatuses : respInitStatuses,
            startTime: bootTime
        )
    }

    private func tryRecover(uid: String) async throws -> PodRuntimeStatus? {
        let metaPath = "\(runDir)/\(uid).meta"
        guard let meta = readMeta(path: metaPath) else { return nil }

        guard let pidStr = try? String(contentsOfFile: meta.pidFilePath, encoding: .utf8),
              let pid = Int32(pidStr.trimmingCharacters(in: .whitespacesAndNewlines)),
              kill(pid, 0) == 0
        else { return nil }

        guard let statusResp = await callStatus(socketPath: meta.socketPath) else { return nil }

        allocatedIPs.insert(meta.ip)
        let bootTime = Date(timeIntervalSince1970: TimeInterval(statusResp.bootTime))
        let dummyProc = Process()
        let entry = ShimEntry(
            uid: uid,
            process: dummyProc,
            socketPath: meta.socketPath,
            pidFilePath: meta.pidFilePath,
            assignedIP: meta.ip,
            bootTime: bootTime,
            pod: meta.pod,
            recoveredPID: pid,
            restartCount: meta.restartCount,
            backoffSeconds: meta.backoffSeconds,
            lastExitCode: meta.lastExitCode,
            lastFinishedAt: meta.lastFinishedAt
        )
        runningShims[uid] = entry

        return statusFromResponse(statusResp, pod: meta.pod, ip: meta.ip, bootTime: bootTime,
                                  restartCount: Int32(meta.restartCount),
                                  lastExitCode: meta.lastExitCode, lastFinishedAt: meta.lastFinishedAt)
    }

    private func cleanup(entry: ShimEntry) {
        runningShims.removeValue(forKey: entry.uid)
        releaseIP(entry.assignedIP)
        // in-process: Exec loopback server を止め、メモリ内 exit code を破棄する。
        entry.serverTask?.cancel()
        inProcessExitCodes.removeValue(forKey: entry.uid)
        try? FileManager.default.removeItem(atPath: entry.socketPath)
        try? FileManager.default.removeItem(atPath: "\(entry.socketPath).exit")
        try? FileManager.default.removeItem(atPath: entry.pidFilePath)
        try? FileManager.default.removeItem(atPath: "\(runDir)/\(entry.uid).meta")

        // rootfs .img を削除する。
        // パスは KanataPodShim.swift の命名規則と一致させる:
        //   shim-initfs-{safeUID}.img
        //   shim-rootfs-{safeUID}-{containerName}.img
        // performRestart では呼ばない (shim 自身が removeItem→再生成するため競合する)。
        let safeUID = entry.uid.replacingOccurrences(of: "/", with: "_")
        let rootfsDir = "\(artifactsDir)/rootfs"
        let initfsPath = "\(rootfsDir)/shim-initfs-\(safeUID).img"
        if FileManager.default.fileExists(atPath: initfsPath) {
            do {
                try FileManager.default.removeItem(atPath: initfsPath)
                logger.info("PodRuntime: removed initfs", metadata: ["path": .string(initfsPath)])
            } catch {
                logger.warning("PodRuntime: failed to remove initfs",
                               metadata: ["path": .string(initfsPath), "error": .string("\(error)")])
            }
        }
        let allContainers = entry.pod.initContainers + entry.pod.containers
        for container in allContainers {
            let rootfsPath = "\(rootfsDir)/shim-rootfs-\(safeUID)-\(container.name).img"
            if FileManager.default.fileExists(atPath: rootfsPath) {
                do {
                    try FileManager.default.removeItem(atPath: rootfsPath)
                    logger.info("PodRuntime: removed rootfs",
                                metadata: ["container": .string(container.name), "path": .string(rootfsPath)])
                } catch {
                    logger.warning("PodRuntime: failed to remove rootfs",
                                   metadata: ["container": .string(container.name),
                                              "path": .string(rootfsPath), "error": .string("\(error)")])
                }
            }
        }
        // e2e-m8 T5 マーカー: grep "PodRuntime: cleanup rootfs" で rootfs GC 完了を確認する。
        logger.info("PodRuntime: cleanup rootfs",
                    metadata: ["uid": .string(entry.uid), "safe_uid": .string(safeUID)])
    }

    /// 孤立 blob を ImageStore から一掃する (best-effort)。
    private func performBlobGC() async {
        let imagesDir = "\(artifactsDir)/images"
        do {
            let store = try ImageStore(path: URL(fileURLWithPath: imagesDir))
            let (deleted, freed) = try await store.cleanUpOrphanedBlobs()
            if !deleted.isEmpty || freed > 0 {
                logger.info("PodRuntime: blob GC completed", metadata: [
                    "deleted_count": .string("\(deleted.count)"),
                    "freed_bytes": .string("\(freed)"),
                ])
            }
        } catch {
            logger.warning("PodRuntime: blob GC failed (non-fatal)", metadata: ["error": "\(error)"])
        }
    }

    // MARK: - Statistics RPC helper

    /// entry のモードに応じて Statistics を取得する。in-process は直呼び、shim-spawn は UDS gRPC。
    private func statisticsFor(entry: ShimEntry) async -> ShimV1_StatisticsResponse? {
        if entry.isInProcess {
            if #available(macOS 26.0, *), let svc = entry.inProcessService?.serviceIfAvailable {
                return try? await svc.statisticsCore()
            }
            return nil
        }
        return await callStatistics(socketPath: entry.socketPath)
    }

    private func callStatistics(socketPath: String) async -> ShimV1_StatisticsResponse? {
        do {
            return try await withGRPCClient(
                transport: .http2NIOPosix(
                    target: .unixDomainSocket(path: socketPath),
                    transportSecurity: .plaintext
                )
            ) { grpcClient in
                let client = PodShim.Client(wrapping: grpcClient)
                var opts = GRPCCore.CallOptions.defaults
                opts.timeout = .seconds(5)
                return try await client.statistics(options: opts)
            }
        } catch {
            logger.debug("PodRuntime: statistics RPC failed",
                         metadata: ["socket": .string(socketPath), "error": .string("\(error)")])
            return nil
        }
    }

    /// シムが終了直前に書き出したコンテナ代表 exit code を読む。
    /// 無ければ nil(シム未終了 or 書き出し前)。
    private func readShimExitCode(socketPath: String) -> Int32? {
        let path = "\(socketPath).exit"
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            logger.debug("PodRuntime: exit file not found or unreadable", metadata: ["path": .string(path)])
            return nil
        }
        let code = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
        logger.debug("PodRuntime: exit file read", metadata: ["path": .string(path), "code": "\(code as Any)"])
        return code
    }

    // MARK: - ContainerRestarter

    /// liveness probe 失敗などで呼ばれる。ADR-0006 Case A: Pod の VM ごと再起動する。
    public func restartContainer(podUID: String, containerName: String) async {
        logger.info("PodRuntime: restartContainer called",
                    metadata: ["uid": .string(podUID), "container": .string(containerName)])
        await triggerRestart(uid: podUID)
    }

    // MARK: - Private: restart

    /// Pod を VM ごと再起動する。backoff/二重再起動チェック付き。
    private func triggerRestart(uid: String) async {
        // 起動中・再起動中なら二重起動を防ぐ
        guard !startingPods.contains(uid), !restartingPods.contains(uid) else {
            logger.debug("PodRuntime: restart skipped (already starting/restarting)",
                         metadata: ["uid": .string(uid)])
            return
        }

        guard var entry = runningShims[uid] else {
            logger.warning("PodRuntime: restart requested but no runningShims entry",
                           metadata: ["uid": .string(uid)])
            return
        }

        // restartPolicy チェック
        let policy = entry.pod.restartPolicy
        guard policy != .never else {
            logger.info("PodRuntime: restart skipped (restartPolicy: Never)",
                        metadata: ["uid": .string(uid)])
            return
        }

        // exit code がわかる場合 OnFailure チェック
        if policy == .onFailure {
            let exitCode: Int32
            if let code = readShimExitCode(socketPath: entry.socketPath) {
                exitCode = code
            } else if entry.recoveredPID != nil {
                exitCode = 0
            } else {
                exitCode = entry.isAlive ? 0 : entry.process.terminationStatus
            }
            guard exitCode != 0 else {
                logger.info("PodRuntime: restart skipped (restartPolicy: OnFailure, exit 0)",
                            metadata: ["uid": .string(uid)])
                return
            }
        }

        // CrashLoopBackOff: クラッシュごとに backoffSeconds だけ待ってから再起動する。
        // 待機秒数は 10s → 20s → 40s → … → 300s cap で、再起動のたびに倍化する。
        // restartCount はクラッシュごとに +1 する。
        // (以前は backoffDeadline を performRestart が引き継がず毎回 nil リセットされ、
        //  常に即時再起動になって backoff が一切効いていなかった。)
        restartingPods.insert(uid)

        let waitSeconds = entry.backoffSeconds
        entry.restartCount += 1
        entry.backoffSeconds = min(entry.backoffSeconds * 2, 300.0)
        // backoffDeadline は status 表示用に「再起動予定時刻」を記録する。
        entry.backoffDeadline = Date().addingTimeInterval(waitSeconds)
        runningShims[uid] = entry

        logger.info("PodRuntime: scheduling restart (CrashLoopBackOff)",
                    metadata: ["uid": .string(uid),
                               "restart_count": .stringConvertible(entry.restartCount),
                               "wait_seconds": .stringConvertible(Int(waitSeconds)),
                               "next_backoff_seconds": .stringConvertible(entry.backoffSeconds)])

        Task { [weak self] in
            if waitSeconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(waitSeconds * 1_000_000_000))
            }
            guard let self else { return }
            await self.performRestart(uid: uid)
        }
    }

    /// 実際に shim を停止 → 再スポーンする。actor のコンテキストで実行される。
    private func performRestart(uid: String) async {
        defer { restartingPods.remove(uid) }

        guard let entry = runningShims[uid] else {
            logger.warning("PodRuntime: performRestart: entry not found",
                           metadata: ["uid": .string(uid)])
            return
        }

        let restartCount = entry.restartCount
        let pod = entry.pod
        let ip = entry.assignedIP

        logger.info("PodRuntime: performing VM restart",
                    metadata: ["uid": .string(uid),
                               "restart_count": .stringConvertible(restartCount),
                               "mode": .string(entry.isInProcess ? "in-process" : "shim-spawn")])

        // --- M23 Stage B: in-process restart 経路 ---
        // crash 後 VM はプロセス内サービスごと作り直す (PID reattach は無い)。
        if entry.isInProcess {
            await performRestartInProcess(uid: uid, entry: entry)
            return
        }

        // 古い shim を停止: SIGTERM → 5s 待機 → SIGKILL
        if entry.isAlive {
            entry.process.terminate()
            for _ in 0..<50 {
                if !entry.isAlive { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if entry.isAlive {
                kill(entry.process.processIdentifier, SIGKILL)
            }
        }

        // 古い shim ファイルを掃除(IP は再利用するので解放しない)
        // .exit は前インスタンスの exit code が残るので必ず消す(再クラッシュ時に新しい値で上書きされる)
        try? FileManager.default.removeItem(atPath: entry.socketPath)
        try? FileManager.default.removeItem(atPath: "\(entry.socketPath).exit")
        try? FileManager.default.removeItem(atPath: entry.pidFilePath)
        runningShims.removeValue(forKey: uid)

        // 新しい shim をスポーン
        let socketPath = entry.socketPath
        let pidFilePath = entry.pidFilePath

        let proc: Process
        do {
            proc = try spawnShim(uid: uid, socketPath: socketPath, pidFilePath: pidFilePath)
        } catch {
            logger.error("PodRuntime: restart spawnShim failed — will retry after backoff",
                         metadata: ["uid": .string(uid), "error": "\(error)"])
            // entry を backoff 状態で復元し、再度 triggerRestart がスケジュールされるよう
            // exitCallback → reconcilePod → getPodStatus → triggerRestart の流れを維持する
            let retryEntry = ShimEntry(
                uid: uid, process: Process(), socketPath: socketPath, pidFilePath: pidFilePath,
                assignedIP: ip, bootTime: entry.bootTime, pod: pod, recoveredPID: nil,
                restartCount: restartCount, backoffSeconds: entry.backoffSeconds,
                backoffDeadline: Date().addingTimeInterval(entry.backoffSeconds),
                lastExitCode: entry.lastExitCode, lastFinishedAt: entry.lastFinishedAt
            )
            runningShims[uid] = retryEntry
            await exitCallback?(uid)
            return
        }

        guard await waitForReady(process: proc, timeout: 30) else {
            proc.terminate()
            logger.error("PodRuntime: restart READY timeout — will retry after backoff",
                         metadata: ["uid": .string(uid)])
            let retryEntry = ShimEntry(
                uid: uid, process: Process(), socketPath: socketPath, pidFilePath: pidFilePath,
                assignedIP: ip, bootTime: entry.bootTime, pod: pod, recoveredPID: nil,
                restartCount: restartCount, backoffSeconds: entry.backoffSeconds,
                backoffDeadline: Date().addingTimeInterval(entry.backoffSeconds),
                lastExitCode: entry.lastExitCode, lastFinishedAt: entry.lastFinishedAt
            )
            runningShims[uid] = retryEntry
            await exitCallback?(uid)
            return
        }

        let createResp: ShimV1_CreatePodResponse
        do {
            createResp = try await callCreatePod(socketPath: socketPath, pod: pod, assignedIP: ip)
        } catch {
            proc.terminate()
            logger.error("PodRuntime: restart CreatePod RPC failed — will retry after backoff",
                         metadata: ["uid": .string(uid), "error": "\(error)"])
            let retryEntry = ShimEntry(
                uid: uid, process: Process(), socketPath: socketPath, pidFilePath: pidFilePath,
                assignedIP: ip, bootTime: entry.bootTime, pod: pod, recoveredPID: nil,
                restartCount: restartCount, backoffSeconds: entry.backoffSeconds,
                backoffDeadline: Date().addingTimeInterval(entry.backoffSeconds),
                lastExitCode: entry.lastExitCode, lastFinishedAt: entry.lastFinishedAt
            )
            runningShims[uid] = retryEntry
            await exitCallback?(uid)
            return
        }

        let bootTime = Date(timeIntervalSince1970: TimeInterval(createResp.bootTime))
        persistMeta(uid: uid, ip: ip, socketPath: socketPath, pidFilePath: pidFilePath, pod: pod,
                    restartCount: restartCount, backoffSeconds: entry.backoffSeconds,
                    lastExitCode: entry.lastExitCode, lastFinishedAt: entry.lastFinishedAt)

        // restartCount / backoff / lastState を前回の entry から引き継ぐ
        // (runningShims は既に removeValue 済みなので entry の値を使う)
        let newEntry = ShimEntry(
            uid: uid,
            process: proc,
            socketPath: socketPath,
            pidFilePath: pidFilePath,
            assignedIP: ip,
            bootTime: bootTime,
            pod: pod,
            recoveredPID: nil,
            restartCount: restartCount,
            backoffSeconds: entry.backoffSeconds,
            // backoffDeadline を引き継がないと再起動成功のたびに nil リセットされ
            // 次のクラッシュが必ず「即時再起動」パスに落ちて backoff が一切効かなくなる。
            backoffDeadline: entry.backoffDeadline,
            lastExitCode: entry.lastExitCode,
            lastFinishedAt: entry.lastFinishedAt
        )
        runningShims[uid] = newEntry

        logger.info("PodRuntime: VM restarted successfully",
                    metadata: ["uid": .string(uid),
                               "restart_count": .stringConvertible(restartCount),
                               "ip": .string(ip)])

        // PodController に再起動完了を通知 (status を Running に更新させる)
        await exitCallback?(uid)
    }

    /// in-process pod を作り直して再起動する。VM はプロセス内サービスごと再生成する。
    private func performRestartInProcess(uid: String, entry: ShimEntry) async {
        let restartCount = entry.restartCount
        let pod = entry.pod
        let ip = entry.assignedIP
        let socketPath = entry.socketPath
        let pidFilePath = entry.pidFilePath

        // 古いサービスを停止する (明示停止扱いで onPodExited を抑制)。
        stoppingPods.insert(uid)
        if #available(macOS 26.0, *), let svc = entry.inProcessService?.serviceIfAvailable, !svc.isStopped {
            await svc.requestStop(gracePeriodSeconds: 0)
        }
        entry.serverTask?.cancel()
        stoppingPods.remove(uid)

        // 古い socket/exit を掃除し、メモリ内 exit code を破棄する。
        try? FileManager.default.removeItem(atPath: socketPath)
        try? FileManager.default.removeItem(atPath: "\(socketPath).exit")
        inProcessExitCodes.removeValue(forKey: uid)
        runningShims.removeValue(forKey: uid)

        func restoreRetryEntry(reason: String) {
            logger.error("PodRuntime: in-process restart failed — will retry after backoff",
                         metadata: ["uid": .string(uid), "reason": .string(reason)])
            let retryEntry = ShimEntry(
                uid: uid, process: Process(), socketPath: socketPath, pidFilePath: pidFilePath,
                assignedIP: ip, bootTime: entry.bootTime, pod: pod, recoveredPID: nil,
                restartCount: restartCount, backoffSeconds: entry.backoffSeconds,
                backoffDeadline: Date().addingTimeInterval(entry.backoffSeconds),
                lastExitCode: entry.lastExitCode, lastFinishedAt: entry.lastFinishedAt
            )
            runningShims[uid] = retryEntry
        }

        guard #available(macOS 26.0, *) else {
            restoreRetryEntry(reason: "macOS 26+ required")
            await exitCallback?(uid)
            return
        }

        let service: PodHost.PodShimService
        let serverTask: Task<Void, Never>
        let bootTime: Date
        do {
            (service, serverTask, bootTime) = try await bootInProcess(
                uid: uid, pod: pod, assignedIP: ip, socketPath: socketPath
            )
        } catch {
            restoreRetryEntry(reason: "boot: \(error)")
            await exitCallback?(uid)
            return
        }

        persistMeta(uid: uid, ip: ip, socketPath: socketPath, pidFilePath: pidFilePath, pod: pod,
                    restartCount: restartCount, backoffSeconds: entry.backoffSeconds,
                    lastExitCode: entry.lastExitCode, lastFinishedAt: entry.lastFinishedAt)

        let newEntry = ShimEntry(
            uid: uid,
            process: Process(),
            socketPath: socketPath,
            pidFilePath: pidFilePath,
            assignedIP: ip,
            bootTime: bootTime,
            pod: pod,
            recoveredPID: nil,
            inProcessService: InProcessServiceBox(service),
            serverTask: serverTask,
            restartCount: restartCount,
            backoffSeconds: entry.backoffSeconds,
            backoffDeadline: entry.backoffDeadline,
            lastExitCode: entry.lastExitCode,
            lastFinishedAt: entry.lastFinishedAt
        )
        runningShims[uid] = newEntry

        logger.info("PodRuntime: in-process VM restarted successfully",
                    metadata: ["uid": .string(uid),
                               "restart_count": .stringConvertible(restartCount),
                               "ip": .string(ip)])
        await exitCallback?(uid)
    }
}

// MARK: - ShimEntry

struct ShimEntry: Sendable {
    let uid: String
    let process: Process
    let socketPath: String
    let pidFilePath: String
    let assignedIP: String
    let bootTime: Date
    let pod: PodSpec
    /// recoverPods で再接続した場合のシム PID。
    /// この場合 process は dummyProc (isRunning=false) なので PID で生存確認する。
    let recoveredPID: Int32?
    /// in-process モード (M23 Stage B) の VM スーパバイザ参照。
    /// 非 nil のとき外部 Process は使わず、このサービスを直接 await 呼びする。
    /// PodShimService は @unchecked Sendable。Sendable 境界を越えるためボックスで包む。
    let inProcessService: InProcessServiceBox?
    /// in-process モードの Exec loopback gRPC server を駆動する Task。
    /// stopPod / cleanup でキャンセルする。
    let serverTask: Task<Void, Never>?
    /// 再起動回数。CrashLoopBackOff の表示と backoff 計算に使う。
    var restartCount: Int
    /// 現在の backoff 待機秒数。10s→20s→40s→…→300s cap。再起動成功後も維持する。
    var backoffSeconds: Double
    /// 次回再起動が許可される時刻。backoff 待機中は nil 以外。
    var backoffDeadline: Date?
    /// 前インスタンスの終了 exit code。K8s lastState.terminated.exitCode に対応。再起動後のみ non-nil。
    var lastExitCode: Int32?
    /// 前インスタンスの終了時刻。K8s lastState.terminated.finishedAt に対応。
    var lastFinishedAt: Date?

    init(
        uid: String,
        process: Process,
        socketPath: String,
        pidFilePath: String,
        assignedIP: String,
        bootTime: Date,
        pod: PodSpec,
        recoveredPID: Int32?,
        inProcessService: InProcessServiceBox? = nil,
        serverTask: Task<Void, Never>? = nil,
        restartCount: Int = 0,
        backoffSeconds: Double = 10.0,
        backoffDeadline: Date? = nil,
        lastExitCode: Int32? = nil,
        lastFinishedAt: Date? = nil
    ) {
        self.uid = uid
        self.process = process
        self.socketPath = socketPath
        self.pidFilePath = pidFilePath
        self.assignedIP = assignedIP
        self.bootTime = bootTime
        self.pod = pod
        self.recoveredPID = recoveredPID
        self.inProcessService = inProcessService
        self.serverTask = serverTask
        self.restartCount = restartCount
        self.backoffSeconds = backoffSeconds
        self.backoffDeadline = backoffDeadline
        self.lastExitCode = lastExitCode
        self.lastFinishedAt = lastFinishedAt
    }

    /// in-process モードかどうか。inProcessService が非 nil なら true。
    var isInProcess: Bool { inProcessService != nil }

    /// シムが生存しているかを確認する。
    /// - in-process: サービスが stopped 状態でなければ生存とみなす。
    /// - 通常起動: process.isRunning。
    /// - recoverPods 再接続: kill(recoveredPID, 0) == 0。
    var isAlive: Bool {
        if let box = inProcessService {
            if #available(macOS 26.0, *), let podSvc = box.serviceIfAvailable {
                return !podSvc.isStopped
            }
            return true
        }
        if let pid = recoveredPID {
            return kill(pid, 0) == 0
        }
        return process.isRunning
    }
}

// MARK: - InProcessServiceBox

/// PodHost.PodShimService を Sendable 境界を越えて ShimEntry に持たせるためのボックス。
/// PodShimService は @unchecked Sendable かつ @available(macOS 26.0, *) なので、
/// 非ガードな格納のため AnyObject で保持し、ガード下のアクセサでキャストして取り出す。
final class InProcessServiceBox: @unchecked Sendable {
    private let object: AnyObject
    init(_ object: AnyObject) { self.object = object }

    @available(macOS 26.0, *)
    var service: PodHost.PodShimService { object as! PodHost.PodShimService }

    @available(macOS 26.0, *)
    var serviceIfAvailable: PodHost.PodShimService? { object as? PodHost.PodShimService }
}

// MARK: - MetricsProvider

extension PodRuntimeImpl: MetricsProvider {
    /// 全 shim に Statistics RPC を並行発行し、ノード+コンテナメトリクスを集約する。
    /// gateway UID と停止済み shim は対象外。
    public func collectMetrics() async -> NodeMetricsSnapshot {
        let entries = runningShims.values.filter { entry in
            entry.uid != Self.gatewayUID && entry.isAlive
        }
        let timestamp = Date()

        var allContainers: [PodContainerMetrics] = []
        var nodeCPUUsec: UInt64 = 0
        var nodeMemWSBytes: UInt64 = 0

        await withTaskGroup(of: (ShimEntry, ShimV1_StatisticsResponse?).self) { group in
            for entry in entries {
                group.addTask {
                    let resp = await self.statisticsFor(entry: entry)
                    return (entry, resp)
                }
            }
            for await (entry, resp) in group {
                guard let resp else { continue }
                let startTime = entry.bootTime
                for cstat in resp.containers {
                    let cpuSec = Double(cstat.cpuUsageUsec) / 1_000_000.0
                    allContainers.append(PodContainerMetrics(
                        namespace: entry.pod.namespace,
                        podName: entry.pod.name,
                        podUID: entry.pod.uid,
                        containerName: cstat.id,
                        cpuUsageSeconds: cpuSec,
                        memoryWorkingSetBytes: cstat.memoryWorkingSetBytes,
                        startTime: startTime
                    ))
                    nodeCPUUsec += cstat.cpuUsageUsec
                    nodeMemWSBytes += cstat.memoryWorkingSetBytes
                }
            }
        }

        return NodeMetricsSnapshot(
            nodeCPUUsageSeconds: Double(nodeCPUUsec) / 1_000_000.0,
            nodeMemoryWorkingSetBytes: nodeMemWSBytes,
            timestamp: timestamp,
            containers: allContainers
        )
    }
}

// MARK: - AssocKey

private enum AssocKey {
    nonisolated(unsafe) static var readyFile = 0
    nonisolated(unsafe) static var readyFilePath = 0
}

// MARK: - Comparable extension for clamped

extension Comparable {
    fileprivate func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
