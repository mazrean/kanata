// PodHost — per-pod VM スーパバイザ核ライブラリ (M23 Stage A)
//
// 由来: kanata-pod-shim/KanataPodShim.swift から PodShimService と補助型を抽出。
// kanata-pod-shim 実行ファイルはこのライブラリを gRPC サーバーで包む薄い main に縮退する。
// Stage B では PodRuntime がこのライブラリを直接 import し、shim spawn を置換する。
//
// CreatePod のフロー:
//   1. vmnet network の入手 (VmnetSource):
//      - .netd(serviceName): netd XPC → blob → create_with_serialization (shim-process 後方互換)
//      - .injected(ref:subnet:gateway:): 呼び出し側所有の vmnet_network_ref を直接使う
//        (統合案: クラスタあたり予約 1 の鍵。pod 個別では CFRelease しない)
//   2. NATNetworkInterface(reference:) → LinuxPod ブート
//   3. Status / StopPod / Statistics / Exec RPC を提供

import Containerization
import ContainerizationExtras
import ContainerizationOCI
import Darwin
import Foundation
import GRPCCore
import KanataCore
import KanataShimAPI
import Logging
import NetdXPC
import VmnetSupport
import XPC
import struct ContainerizationOS.Terminal
import vmnet

// vmnet_network_ref は CF_BRIDGED_TYPE アノテーション無しの struct vmnet_network * なので
// Swift の ARC 管理外。vmnet.h "Use CFRelease() to release the network object" に従い
// C シンボルを直接引き出して解放する。注入経路 (.injected) では呼び出し側 (host) が
// 一括解放するためここでは解放しない。netd 経路 (自分で deserialize した ref) のみ解放する。
@_silgen_name("CFRelease")
private func _cfRelease(_ cf: UnsafeRawPointer)

// MARK: - VmnetSource

/// CreatePod 時に vmnet network をどう入手するかを表す注入式の分岐 (M23 Stage A)。
///
/// - `.netd`: 旧経路。netd XPC から blob を受けて自プロセス内で
///   `vmnet_network_create_with_serialization` で復元する。ref の所有は shim 側にあり、
///   pod 終了時に CFRelease する (`ownsRef == true`)。shim-process モードの後方互換。
/// - `.injected`: 新経路。呼び出し側 (将来の run-node/PodRuntime) が所有する
///   `vmnet_network_ref` を受け取り、`create_with_serialization` も netd 接続もせず
///   その ref で直接 `NATNetworkInterface(reference:)` を作る。ref の所有は呼び出し側に
///   あり、pod 個別では CFRelease しない (`ownsRef == false`)。host が一括解放する。
@available(macOS 26.0, *)
public enum VmnetSource: Sendable {
    /// netd XPC service 名を渡して blob を取得し deserialize する (旧経路)。
    case netd(serviceName: String)
    /// 呼び出し側所有の vmnet_network_ref と確定済み subnet/gateway を渡す (新経路)。
    /// subnet は "x.x.x.0" 形式、gateway は host bridge IP (".1")。
    case injected(ref: VmnetRefBox, subnet: String, gateway: String)
}

// MARK: - PodShimService

@available(macOS 26.0, *)
public final class PodShimService: PodShim.SimpleServiceProtocol, @unchecked Sendable {
    private let podUID: String
    private let logger: Logger
    private let lock = NSLock()
    /// シム終了直前にコンテナ代表 exit code を書き出すファイル。
    /// シムプロセスの終了コードは常に 0 なので、PodRuntime がここを読んで
    /// lastState.terminated.exitCode / restartPolicy 判定に使う。
    private let exitFilePath: String
    /// 注入経路 (.injected) のとき、in-process API から渡された vmnet ソースを
    /// CreatePod 時に使う。request.netdService より優先する。nil なら netd 経路。
    private let injectedVmnetSource: VmnetSource?

    /// in-process モード (M23 Stage B): PodRuntime がこのサービスをプロセス内で直接保持する。
    /// true のとき requestStop は `exit(0)` を呼ばず、代わりに停止/終了を callback で通知する。
    /// shim プロセス経路 (false) では従来どおり `exit(0)` でプロセスを終わらせる。
    private let inProcess: Bool

    /// in-process モードで「全 app コンテナが exit して VM が停止した」ときに呼ばれる。
    /// PodRuntime はこれを受けて restartPolicy 判定 / restart / Succeeded・Failed 遷移を行う。
    /// 代表 exit code を渡す。lock 外で呼ばれる。
    private let onPodExited: (@Sendable (Int32) -> Void)?

    // virtiofs で全 Pod VM に注入する kanata-probe バイナリの VM 内絶対パス。
    // ProbeRunner.kanataProbePath と一致させること。
    private static let kanataProbePath = "/run/kanata/bin/kanata-probe"

    // VM lifecycle state (protected by lock)
    private var vmState: VMState = .idle
    private var vmPod: LinuxPod?
    private var bootTime: Int64 = 0
    private var assignedIP: String = ""
    // containerStatuses: id → (state, exitCode, reason)
    private var containerStatuses: [String: ContainerStatusEntry] = [:]
    // vmnet_network_ref を生存させる + 終了時に CFRelease するための保持
    private var vmnetRef: VmnetRefBox?
    // この ref を pod 終了時に CFRelease するか。
    // netd 経路 (自分で deserialize した ref) は true、注入経路 (host 所有) は false。
    private var ownsVmnetRef: Bool = false
    // vmnet 二重解放防止フラグ (lock で保護)
    private var vmnetReleased: Bool = false
    // createPod の完了を待つ continuation
    private var createPodContinuation: CheckedContinuation<ShimV1_CreatePodResponse, Error>?

    private struct ContainerStatusEntry {
        var state: String
        var exitCode: Int32
        var reason: String
    }

    private enum VMState: String {
        case idle = "idle"
        case starting = "starting"
        case running = "running"
        case stopping = "stopping"
        case stopped = "stopped"
    }

    /// - Parameters:
    ///   - injectedVmnetSource: `.injected` を渡すと CreatePod が netd 接続を一切せず
    ///     その ref で VM を起動する (Stage B の in-process 経路)。
    ///     nil または `.netd` のときは request.netdService 経由の旧経路で動く。
    public init(podUID: String, socketPath: String, logger: Logger,
                injectedVmnetSource: VmnetSource? = nil,
                inProcess: Bool = false,
                onPodExited: (@Sendable (Int32) -> Void)? = nil) {
        self.podUID = podUID
        self.exitFilePath = "\(socketPath).exit"
        self.logger = logger
        self.injectedVmnetSource = injectedVmnetSource
        self.inProcess = inProcess
        self.onPodExited = onPodExited
    }

    /// 現在の vmState を返す (in-process 経路で PodRuntime が生死を判定するため)。
    public var isStopped: Bool {
        lock.withLock { vmState == .stopped }
    }

    // MARK: - CreatePod

    public func createPod(
        request: ShimV1_CreatePodRequest,
        context: GRPCCore.ServerContext
    ) async throws -> ShimV1_CreatePodResponse {
        try await createPodCore(request: request)
    }

    /// CreatePod の本体。in-process 経路 (PodRuntime 直呼び) と gRPC 経路で共有する。
    public func createPodCore(
        request: ShimV1_CreatePodRequest
    ) async throws -> ShimV1_CreatePodResponse {
        logger.info("CreatePod RPC", metadata: [
            "pod_uid": .string(request.podUID),
            "assigned_ip": .string(request.assignedIP),
            "netd_service": .string(request.netdService),
            "kernel": .string(request.kernelPath),
            "init_containers": "\(request.initContainers.count)",
            "containers": "\(request.containers.count)",
            "volumes": "\(request.volumes.count)",
        ])

        let allContainerIDs = request.initContainers.map(\.id) + request.containers.map(\.id)
        lock.withLock {
            vmState = .starting
            assignedIP = request.assignedIP
            containerStatuses = Dictionary(uniqueKeysWithValues: allContainerIDs.map {
                ($0, ContainerStatusEntry(state: "waiting", exitCode: 0, reason: ""))
            })
        }

        do {
            let resp = try await bootVM(request: request)
            return resp
        } catch {
            lock.withLock {
                vmState = .stopped
                for key in containerStatuses.keys {
                    containerStatuses[key] = ContainerStatusEntry(
                        state: "terminated",
                        exitCode: -1,
                        reason: "\(error)"
                    )
                }
            }
            logger.error("CreatePod failed", metadata: ["error": "\(error)"])
            throw error
        }
    }

    // MARK: - Status

    public func status(
        request: ShimV1_StatusRequest,
        context: GRPCCore.ServerContext
    ) async throws -> ShimV1_StatusResponse {
        statusCore()
    }

    /// Status の本体。in-process 経路と gRPC 経路で共有する。
    public func statusCore() -> ShimV1_StatusResponse {
        let (state, bt, ip, statuses) = lock.withLock {
            (vmState.rawValue, bootTime, assignedIP, containerStatuses)
        }

        var resp = ShimV1_StatusResponse()
        resp.podUID = podUID
        resp.vmState = state
        resp.bootTime = bt
        resp.assignedIP = ip
        resp.containers = statuses.map { (cid, entry) in
            var cs = ShimV1_ContainerStatus()
            cs.id = cid
            cs.state = entry.state
            cs.exitCode = entry.exitCode
            cs.reason = entry.reason
            return cs
        }
        return resp
    }

    // MARK: - Statistics

    public func statistics(
        request: ShimV1_StatisticsRequest,
        context: GRPCCore.ServerContext
    ) async throws -> ShimV1_StatisticsResponse {
        try await statisticsCore()
    }

    /// Statistics の本体。in-process 経路と gRPC 経路で共有する。
    public func statisticsCore() async throws -> ShimV1_StatisticsResponse {
        let (pod, bt) = lock.withLock { (vmPod, bootTime) }

        var resp = ShimV1_StatisticsResponse()
        resp.bootTime = bt

        guard let pod else {
            // VM 停止後 — 空コンテナ配列で返す (metrics-server は欠損許容)
            return resp
        }

        let stats = (try? await pod.statistics(categories: [.cpu, .memory])) ?? []
        for containerStat in stats {
            var cs = ShimV1_ContainerStats()
            cs.id = containerStat.id
            if let cpu = containerStat.cpu {
                cs.cpuUsageUsec = cpu.usageUsec
            }
            if let mem = containerStat.memory {
                cs.memoryUsageBytes = mem.usageBytes
                cs.memoryLimitBytes = mem.limitBytes
                // working_set = usageBytes - inactiveFile (0 クランプ、cAdvisor 規約)
                let workingSet = mem.usageBytes > mem.inactiveFile
                    ? mem.usageBytes - mem.inactiveFile
                    : 0
                cs.memoryWorkingSetBytes = workingSet
            }
            resp.containers.append(cs)
        }

        return resp
    }

    // MARK: - StopPod

    public func stopPod(
        request: ShimV1_StopPodRequest,
        context: GRPCCore.ServerContext
    ) async throws -> ShimV1_StopPodResponse {
        logger.info("StopPod RPC", metadata: ["grace": "\(request.gracePeriodSeconds)"])
        await requestStop(gracePeriodSeconds: request.gracePeriodSeconds)
        return ShimV1_StopPodResponse()
    }

    // Exec RPC: bidi streaming。最初のメッセージは必ず setup、以降は stdin_chunk/resize/stdin_close。
    public func exec(
        request: GRPCCore.StreamingServerRequest<ShimV1_ExecClientMessage>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.StreamingServerResponse<ShimV1_ExecServerMessage> {
        // --- setup メッセージを先読み ---
        var msgIter = request.messages.makeAsyncIterator()
        guard let firstMsg = try await msgIter.next(),
              case .setup(let setup) = firstMsg.payload
        else {
            throw GRPCCore.RPCError(code: .invalidArgument, message: "first message must be ExecSetup")
        }

        let pod = lock.withLock { vmPod }
        guard let pod else {
            throw GRPCCore.RPCError(code: .failedPrecondition, message: "VM not running")
        }

        logger.info("Exec RPC", metadata: [
            "container": .string(setup.containerID),
            "process_id": .string(setup.processID),
            "command": "\(setup.command)",
            "tty": "\(setup.tty)",
        ])

        // --- stdout/stderr を gRPC stream に繋ぐブリッジ ---
        // Containerization の Writer は同期、RPCWriter は async のため AsyncStream で仲介する。
        let outputBridge = ExecOutputBridge()

        // --- stdin ブリッジ: AsyncStream を ReaderStream adapter でラップ ---
        let (stdinStream, stdinCont) = AsyncStream<Data>.makeStream()
        let stdinReader = GRPCStdinReader(stream: stdinStream)

        // msgIter は non-Sendable だがここでは Task B のみがアクセスするため安全。
        // nonisolated(unsafe) でラップして Sendable 境界チェックを回避する。
        nonisolated(unsafe) var unsafeIter = msgIter

        return GRPCCore.StreamingServerResponse(of: ShimV1_ExecServerMessage.self) { [weak self] writer in
            guard let self else {
                return [:]
            }

            // --- CreateProcess: execInContainer で vminitd にプロセス仕様を送信 ---
            let processID = setup.processID.isEmpty ? UUID().uuidString : setup.processID
            self.logger.debug("exec: creating process in vminitd", metadata: [
                "container": .string(setup.containerID),
                "process_id": .string(processID),
                "command": "\(setup.command.isEmpty ? ["sh"] : setup.command)",
                "tty": "\(setup.tty)",
                "tty_rows": "\(setup.ttyRows)",
                "tty_cols": "\(setup.ttyCols)",
                "working_dir": .string(setup.workingDir.isEmpty ? "(default)" : setup.workingDir),
                "env_count": "\(setup.env.count)",
            ])
            let process = try await pod.execInContainer(
                setup.containerID,
                processID: processID
            ) { config in
                config.arguments = setup.command.isEmpty ? ["sh"] : setup.command
                if !setup.env.isEmpty { config.environmentVariables = setup.env }
                if !setup.workingDir.isEmpty { config.workingDirectory = setup.workingDir }
                config.stdin = stdinReader
                if setup.tty {
                    config.terminal = true
                    config.stdout = outputBridge.makeWriter(isStdout: true)
                    // TTY 時: stderr は stdout に統合されるため nil のまま
                } else {
                    config.terminal = false
                    config.stdout = outputBridge.makeWriter(isStdout: true)
                    config.stderr = outputBridge.makeWriter(isStdout: false)
                }
            }
            self.logger.info("exec: process created (vminitd CreateProcess OK)", metadata: [
                "container": .string(setup.containerID),
                "process_id": .string(processID),
                "tty": "\(setup.tty)",
            ])

            // --- StartProcess ---
            try await process.start()
            self.logger.info("exec: process started (vminitd StartProcess OK)", metadata: [
                "container": .string(setup.containerID),
                "process_id": .string(processID),
            ])

            // --- 初期リサイズ (TTY のみ) ---
            if setup.tty && (setup.ttyRows > 0 || setup.ttyCols > 0) {
                let cols = UInt16(clamping: setup.ttyCols)
                let rows = UInt16(clamping: setup.ttyRows)
                self.logger.debug("exec: initial resize (ResizeProcess)", metadata: [
                    "container": .string(setup.containerID),
                    "process_id": .string(processID),
                    "cols": "\(cols)",
                    "rows": "\(rows)",
                ])
                try? await process.resize(to: Terminal.Size(width: cols, height: rows))
            }

            // --- 並行処理 ---
            try await withThrowingTaskGroup(of: Void.self) { group in
                // Task A: outputBridge の stream を消費して gRPC writer に書く
                group.addTask {
                    for await chunk in outputBridge.stream {
                        var msg = ShimV1_ExecServerMessage()
                        switch chunk {
                        case .stdout(let data): msg.stdoutChunk = data
                        case .stderr(let data): msg.stderrChunk = data
                        }
                        try await writer.write(msg)
                    }
                }

                // Task B: クライアントからの stdin_chunk / resize / stdin_close を処理
                // unsafeIter は nonisolated(unsafe) でラップ済み。この Task のみがアクセスする。
                group.addTask {
                    defer { stdinCont.finish() }
                    while let msg = try await unsafeIter.next() {
                        switch msg.payload {
                        case .stdinChunk(let data):
                            stdinCont.yield(data)
                        case .resize(let ev):
                            let cols = UInt16(clamping: ev.cols)
                            let rows = UInt16(clamping: ev.rows)
                            guard cols > 0 && rows > 0 else {
                                self.logger.debug("exec: resize event skipped (cols=0 or rows=0)", metadata: [
                                    "container": .string(setup.containerID),
                                    "process_id": .string(processID),
                                    "cols": "\(cols)", "rows": "\(rows)",
                                ])
                                break
                            }
                            self.logger.debug("exec: resize event (ResizeProcess)", metadata: [
                                "container": .string(setup.containerID),
                                "process_id": .string(processID),
                                "cols": "\(cols)",
                                "rows": "\(rows)",
                            ])
                            try? await process.resize(to: Terminal.Size(width: cols, height: rows))
                        case .stdinClose:
                            return
                        case .setup, .none:
                            break
                        }
                    }
                }

                // Task C: プロセス終了待ち → bridge を閉じ → exit_code を送信 (WaitProcess)
                group.addTask {
                    let status = try await process.wait()
                    // wait() は waitIoComplete() も内部で呼ぶ。I/O 完了後に bridge を閉じる。
                    outputBridge.finish()
                    self.logger.info("exec: process exited (vminitd WaitProcess OK)", metadata: [
                        "container": .string(setup.containerID),
                        "process_id": .string(processID),
                        "exit_code": "\(status.exitCode)",
                    ])
                    var msg = ShimV1_ExecServerMessage()
                    msg.exitCode = status.exitCode
                    try await writer.write(msg)
                }

                // Task A (output drain) と Task C (process wait + exit_code) の両方が終わるのを待つ。
                // Task B (stdin relay) は Task C キャンセルで止まる。
                try await group.waitForAll()
            }

            try? await process.closeStdin()
            try? await process.delete()
            return [:]
        }
    }

    // MARK: - Internal

    public func requestStop(gracePeriodSeconds: UInt32) async {
        let (pod, runningIDs) = lock.withLock { () -> (LinuxPod?, [String]) in
            guard vmState == .running || vmState == .starting else { return (nil, []) }
            vmState = .stopping
            let ids = containerStatuses.compactMap { id, entry in
                entry.state == "running" ? id : nil
            }
            return (vmPod, ids)
        }
        guard let pod else {
            // vmState が .stopping/.stopped/.idle のとき: VM は未起動または既に停止処理中。
            // ここではコンテナ exit code だけ記録してから exit する。
            let (repExitCode, refToRelease): (Int32, VmnetRefBox?) = lock.withLock {
                vmState = .stopped
                let code = containerStatuses.values.first(where: { $0.exitCode != 0 })?.exitCode ?? 0
                // once ガード: 二重解放防止。
                // 注入経路 (ownsVmnetRef == false) では host が一括解放するため解放しない。
                let ref: VmnetRefBox? = (vmnetReleased || !ownsVmnetRef) ? nil : vmnetRef
                if ref != nil { vmnetReleased = true }
                return (code, ref)
            }
            if let ref = refToRelease {
                logger.info("graceful stop (early): releasing vmnet_network_ref")
                _cfRelease(UnsafeRawPointer(ref.ref))
            }
            writeExitFile(repExitCode, context: "early exit")
            if inProcess {
                // in-process: プロセスを終わらせず PodRuntime に通知して return する。
                onPodExited?(repExitCode)
                return
            }
            exit(0)
        }

        // Step 1: 実行中のコンテナ PID1 に SIGTERM を送る (graceful shutdown 要求)
        if !runningIDs.isEmpty {
            logger.info("graceful stop: sending SIGTERM to containers",
                        metadata: ["grace": "\(gracePeriodSeconds)", "containers": "\(runningIDs)"])
            for id in runningIDs {
                do {
                    try await pod.killContainer(id, signal: .term)
                } catch {
                    logger.warning("graceful stop: SIGTERM failed",
                                   metadata: ["container": .string(id), "error": "\(error)"])
                }
            }
        }

        // Step 2: gracePeriod 待機。全コンテナが先に terminated になれば早期終了。
        if gracePeriodSeconds > 0 {
            logger.info("graceful stop: waiting for grace period",
                        metadata: ["grace": "\(gracePeriodSeconds)"])
            let deadlineNS = UInt64(gracePeriodSeconds) * 1_000_000_000
            let startNS = DispatchTime.now().uptimeNanoseconds
            while true {
                let stillRunning = lock.withLock {
                    containerStatuses.values.contains { $0.state == "running" }
                }
                if !stillRunning { break }
                let elapsed = DispatchTime.now().uptimeNanoseconds - startNS
                if elapsed >= deadlineNS { break }
                try? await Task.sleep(nanoseconds: min(100_000_000, deadlineNS - elapsed))
            }
        }

        // Step 3: grace 期間超過後もまだ running なコンテナに SIGKILL を送る
        let remainingIDs = lock.withLock {
            containerStatuses.compactMap { id, entry in
                entry.state == "running" ? id : nil
            }
        }
        if !remainingIDs.isEmpty {
            logger.info("graceful stop: sending SIGKILL to remaining containers",
                        metadata: ["containers": "\(remainingIDs)"])
            for id in remainingIDs {
                do {
                    try await pod.killContainer(id, signal: .kill)
                } catch {
                    logger.warning("graceful stop: SIGKILL failed",
                                   metadata: ["container": .string(id), "error": "\(error)"])
                }
            }
            // SIGKILL の後少し待つ
            try? await Task.sleep(nanoseconds: 200_000_000)
        }

        // Step 4: VM を停止する
        logger.info("graceful stop: stopping VM")
        try? await pod.stop()
        let (repExitCode, refToRelease): (Int32, VmnetRefBox?) = lock.withLock {
            vmState = .stopped
            for key in containerStatuses.keys {
                if containerStatuses[key]?.state == "running" {
                    containerStatuses[key]?.state = "terminated"
                }
            }
            // 代表 exit code: 最初の非ゼロ。全て 0 なら 0。
            // 単一コンテナ Pod ではそのコンテナの exit code そのもの。
            let code = containerStatuses.values.first(where: { $0.exitCode != 0 })?.exitCode ?? 0
            // once ガード: 二重解放防止。VM stop 後に解放するため ref を取り出す。
            // 注入経路 (ownsVmnetRef == false) では host が一括解放するため解放しない。
            let ref: VmnetRefBox? = (vmnetReleased || !ownsVmnetRef) ? nil : vmnetRef
            if ref != nil { vmnetReleased = true }
            return (code, ref)
        }
        // VM stop 完了後に vmnet_network_ref を解放する (VM → network の順序を保証)
        if let ref = refToRelease {
            logger.info("graceful stop: releasing vmnet_network_ref")
            _cfRelease(UnsafeRawPointer(ref.ref))
        }
        // シム終了コードは常に 0 のため、コンテナ exit code をファイルに残して
        // PodRuntime が lastState / restartPolicy 判定に使えるようにする。
        // (in-process でも後方互換のためファイルは書く: readShimExitCode が読む経路を維持。)
        writeExitFile(repExitCode, context: "normal stop")
        logger.info("VM stopped", metadata: ["container_exit_code": "\(repExitCode)"])
        if inProcess {
            onPodExited?(repExitCode)
            return
        }
        exit(0)
    }

    /// コンテナ代表 exit code を exitFilePath に書き出す (best-effort)。
    private func writeExitFile(_ code: Int32, context: String) {
        do {
            try "\(code)\n".write(toFile: exitFilePath, atomically: true, encoding: .utf8)
            logger.info("graceful stop: exit file written",
                        metadata: ["path": .string(exitFilePath), "container_exit_code": "\(code)",
                                   "context": .string(context)])
        } catch {
            logger.error("graceful stop: failed to write exit file",
                         metadata: ["path": .string(exitFilePath), "error": "\(error)",
                                    "context": .string(context)])
        }
    }

    // MARK: - VM boot

    @available(macOS 26.0, *)
    private func bootVM(request: ShimV1_CreatePodRequest) async throws -> ShimV1_CreatePodResponse {
        // --- vmnet network の入手 (注入式 2 分岐: ADR-0022 / M23 Stage A) ---
        // injectedVmnetSource が .injected ならその ref を直接使い、netd 接続も
        // deserialize もしない。それ以外 (.netd / nil) は request.netdService 経由の旧経路。
        let refBox: VmnetRefBox
        let ownsRef: Bool
        // 実効 subnet (".0" 形式)。netd 経路では netd 報告値、注入経路では呼び出し側指定値。
        let resolvedSubnet: String?

        let source: VmnetSource = injectedVmnetSource ?? .netd(serviceName: request.netdService)
        switch source {
        case .injected(let injectedRef, let subnet, let gateway):
            logger.info("vmnet (injected): using host-owned vmnet_network_ref", metadata: [
                "subnet": .string(subnet),
                "gateway": .string(gateway),
            ])
            refBox = injectedRef
            ownsRef = false  // host が一括解放する。pod 個別では CFRelease しない。
            resolvedSubnet = subnet.isEmpty ? nil : subnet

        case .netd(let serviceName):
            // --- netd XPC: blob 取得 ---
            logger.info("connecting to netd", metadata: ["service": .string(serviceName)])
            let client = NetdClient(serviceName: serviceName)
            let netInfo = try await client.getNetworkBlob()
            let blobObj = netInfo.blob.value
            logger.info("netd blob received", metadata: [
                "netd_subnet": .string(netInfo.subnet ?? "(legacy/none)"),
                "netd_mask": .string(netInfo.mask ?? "(legacy/none)"),
            ])

            // --- vmnet 復元 ---
            var deserStatus: vmnet_return_t = .VMNET_FAILURE
            guard let vmRef = vmnet_network_create_with_serialization(blobObj, &deserStatus),
                  deserStatus == .VMNET_SUCCESS
            else {
                logger.error("vmnet_network_create_with_serialization failed: \(deserStatus)")
                throw ShimError("vmnet deserialization failed: \(deserStatus)")
            }
            refBox = VmnetRefBox(vmRef)
            ownsRef = true  // 自分で deserialize した ref。pod 終了時に CFRelease する。
            resolvedSubnet = netInfo.subnet
            logger.info("vmnet_network_ref restored")
        }

        // --- アーティファクト準備 ---
        let artifacts = URL(fileURLWithPath: request.artifactsDir, isDirectory: true)
        let imagesDir = artifacts.appendingPathComponent("images", isDirectory: true)
        let rootfsDir = artifacts.appendingPathComponent("rootfs", isDirectory: true)
        for dir in [imagesDir, rootfsDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let kernelURL = URL(fileURLWithPath: request.kernelPath)
        guard FileManager.default.fileExists(atPath: kernelURL.path) else {
            throw ShimError("kernel not found: \(kernelURL.path)")
        }
        let kernel = Kernel(path: kernelURL, platform: .linuxArm)

        let armPlatform = Platform(arch: "arm64", os: "linux")

        // --- OCI イメージ pull ---
        let store = try ImageStore(path: imagesDir)
        let vminitRef = "ghcr.io/apple/containerization/vminit:0.33.4"
        logger.info("pulling vminit...")
        let initImage = try await store.getInitImage(reference: vminitRef)
        let safeUID = request.podUID.replacingOccurrences(of: "/", with: "_")
        let initfsPath = rootfsDir.appendingPathComponent("shim-initfs-\(safeUID).img")
        try? FileManager.default.removeItem(at: initfsPath)
        let initfsMount = try await initImage.initBlock(at: initfsPath, for: .linuxArm)

        // 全コンテナ (initContainers + containers) のイメージを pull して rootfs を展開
        struct ContainerAsset {
            let spec: ShimV1_ContainerSpec
            let rootfsMount: Containerization.Mount
            let isInit: Bool
        }
        var assets: [ContainerAsset] = []
        for (isInit, specs) in [(true, request.initContainers), (false, request.containers)] {
            for spec in specs {
                let rawRef = spec.image.isEmpty ? "docker.io/library/alpine:3.21" : spec.image
                let imageRef = normalizeImageReference(rawRef)
                logger.info("resolving image", metadata: ["ref": .string(imageRef), "container": .string(spec.id)])
                // ローカル ImageStore に既にあれば network pull をスキップする。
                // store.load() でローカル import されたイメージ(例: gw コンテナ)はここでヒットする。
                let image: Containerization.Image
                if let cached = try? await store.get(reference: imageRef) {
                    logger.info("image found in local store", metadata: ["ref": .string(imageRef)])
                    image = cached
                } else {
                    logger.info("image not in local store, pulling", metadata: ["ref": .string(imageRef)])
                    image = try await store.pull(reference: imageRef, platform: armPlatform)
                }
                let rootfsPath = rootfsDir.appendingPathComponent("shim-rootfs-\(safeUID)-\(spec.id).img")
                try? FileManager.default.removeItem(at: rootfsPath)
                let rootfsMount = try await EXT4Unpacker(blockSizeInBytes: 512).unpack(
                    image, for: armPlatform, at: rootfsPath
                )
                // command/args が空なら OCI イメージのデフォルト Entrypoint+Cmd を使う。
                let cargs: [String] = spec.command + spec.args
                let finalArgs: [String]
                if cargs.isEmpty {
                    let ociConfig = try await image.config(for: armPlatform)
                    let entrypoint = ociConfig.config?.entrypoint ?? []
                    let cmd = ociConfig.config?.cmd ?? []
                    let defaultArgs = entrypoint + cmd
                    finalArgs = defaultArgs.isEmpty ? ["sh"] : defaultArgs
                } else {
                    finalArgs = cargs
                }
                // env: K8s から渡された env があればそれを使い、PATH だけ保証する。
                let baseEnv = ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"]
                let cenv: [String] = spec.env.isEmpty ? baseEnv : spec.env

                // スペックに finalArgs/env を書き込んだコピーを使う
                var patchedSpec = spec
                patchedSpec.command = finalArgs
                patchedSpec.args = []
                patchedSpec.env = cenv

                assets.append(ContainerAsset(
                    spec: patchedSpec,
                    rootfsMount: rootfsMount,
                    isInit: isInit
                ))
            }
        }

        // --- NATNetworkInterface ---
        // M14: subnet 自動整合 — gateway は netd が報告した実 subnet を優先して導出する。
        // netd が subnet を返さない(旧 netd)場合のみ assignedIP からの導出にフォールバックする。
        let ipStr = request.assignedIP  // "192.168.x.y"
        let parts = ipStr.components(separatedBy: ".")
        let ipBase = parts.prefix(3).joined(separator: ".")
        let subnetBase: String
        if let netdSubnet = resolvedSubnet {
            // "x.x.x.0" → "x.x.x"
            let sp = netdSubnet.components(separatedBy: ".")
            subnetBase = sp.count == 4 ? sp.prefix(3).joined(separator: ".") : ipBase
            if subnetBase != ipBase {
                logger.warning("assignedIP が netd subnet と不一致 — kanata 側の subnet 整合を確認せよ", metadata: [
                    "assigned_ip": .string(ipStr),
                    "netd_subnet": .string(netdSubnet),
                ])
            }
        } else {
            subnetBase = ipBase
        }
        let gatewayIP = "\(subnetBase).1"

        let iface = NATNetworkInterface(
            ipv4Address: try CIDRv4("\(ipStr)/24"),
            ipv4Gateway: try IPv4Address(gatewayIP),
            reference: refBox.ref
        )

        // --- LinuxPod ブート ---
        let vmName = "kanata-\(safeUID)"
        let vmm = VZVirtualMachineManager(kernel: kernel, initialFilesystem: initfsMount)
        let pod = try LinuxPod(vmName, vmm: vmm, logger: logger) { config in
            config.cpus = 1
            config.memoryInBytes = 512 * 1024 * 1024
            config.hostname = vmName
            config.interfaces = [iface]
        }

        // 全コンテナを create() 前に登録する(LinuxPod 仕様: create() 前に全 addContainer が必要)
        //
        // virtiofs デバイスは同一 hostPath に対して 1 つ作られ ro/rw が共有される。
        // per-volume の実効 ro = 「そのボリュームを参照する全コンテナが ro のときだけ ro」
        // (union-rw: 1 つでも rw があればデバイスは rw)。
        // ここで全コンテナ横断の effectiveRO マップを事前計算してから addContainer に渡す。
        let allSpecs = assets.map(\.spec)
        let effectiveRO = computeEffectiveRO(allSpecs: allSpecs, volumes: request.volumes)

        // ログディレクトリのベースパス (<run-dir>/pods/<uid>/logs/)
        // run_dir が空の場合はログキャプチャを無効にする(後方互換)
        let logBase: String? = request.runDir.isEmpty
            ? nil
            : "\(request.runDir)/pods/\(request.podUID)/logs"

        if let logBase {
            try FileManager.default.createDirectory(atPath: logBase, withIntermediateDirectories: true)
        }

        // kanata-probe virtiofs share: host 側ディレクトリを全コンテナの /run/kanata/bin に ro mount。
        // probeBinDir が空の場合は注入しない(後方互換/テスト用)。
        let kanataProbeMounts: [Containerization.Mount] =
            request.probeBinDir.isEmpty ? [] : [
                Mount.share(
                    source: request.probeBinDir,
                    destination: "/run/kanata/bin",
                    options: ["ro"]
                )
            ]

        for asset in assets {
            let spec = asset.spec
            let volumeMounts = buildVolumeMounts(
                containerSpec: spec,
                volumes: request.volumes,
                effectiveRO: effectiveRO
            )
            // stdout と stderr を同一 CRI ログファイルに多重化する
            // logBase が nil(run_dir 未設定)のときはキャプチャ無効
            let criLog: CRILogFile? = logBase.map {
                CRILogFile(path: "\($0)/\(spec.id).log")
            }
            try await pod.addContainer(spec.id, rootfs: asset.rootfsMount) { config in
                config.process.arguments = spec.command
                config.process.environmentVariables = spec.env
                if !spec.workingDir.isEmpty {
                    config.process.workingDirectory = spec.workingDir
                }
                config.mounts += volumeMounts
                config.mounts += kanataProbeMounts
                if let criLog {
                    config.process.stdout = criLog.stdoutWriter
                    config.process.stderr = criLog.stderrWriter
                }
            }
        }

        try await pod.create()

        // resolv.conf の内容を生成する
        let resolvConfContent = buildResolvConf(dns: request.dnsConfig, namespace: request.namespace)
        logger.info("resolv.conf generated",
                    metadata: ["policy": .string(request.dnsConfig.policy), "len": "\(resolvConfContent.count)"])

        // initContainers を順序実行: 各 init が exit 0 で完了するまで次に進まない
        for asset in assets where asset.isInit {
            let cid = asset.spec.id
            lock.withLock { containerStatuses[cid]?.state = "running" }
            logger.info("starting initContainer", metadata: ["id": .string(cid)])
            try await pod.startContainer(cid)

            // resolv.conf を注入 (best-effort: 失敗してもコンテナ起動は継続する)
            await injectResolvConf(pod: pod, containerID: cid, content: resolvConfContent)

            // waitContainer で PID 1 の終了を待つ
            let status = try await pod.waitContainer(cid)
            lock.withLock {
                containerStatuses[cid] = ContainerStatusEntry(
                    state: "terminated",
                    exitCode: status.exitCode,
                    reason: ""
                )
            }
            logger.info("initContainer exited", metadata: [
                "id": .string(cid),
                "exit_code": "\(status.exitCode)",
            ])
            guard status.exitCode == 0 else {
                throw ShimError("initContainer \(cid) failed with exit code \(status.exitCode)")
            }
        }

        // 本体コンテナを全て起動
        for asset in assets where !asset.isInit {
            let cid = asset.spec.id
            lock.withLock { containerStatuses[cid]?.state = "running" }
            logger.info("starting container", metadata: ["id": .string(cid)])
            try await pod.startContainer(cid)

            // resolv.conf を注入 (best-effort)
            await injectResolvConf(pod: pod, containerID: cid, content: resolvConfContent)
        }

        let now = Int64(Date().timeIntervalSince1970)
        lock.withLock {
            vmState = .running
            vmPod = pod
            vmnetRef = refBox
            ownsVmnetRef = ownsRef
            bootTime = now
        }

        logger.info("VM booted", metadata: [
            "vm": .string(vmName),
            "ip": .string(ipStr),
            "boot_time": "\(now)",
        ])

        // 本体コンテナの PID 1 終了を waitContainer で監視する。
        // 全本体コンテナが terminated になったら VM を stop して vmState を stopped に遷移させる。
        // これにより restartPolicy: Never の Pod が正常終了したときに phase が Succeeded になる。
        let appContainerIDs = assets.filter { !$0.isInit }.map(\.spec.id)
        for asset in assets where !asset.isInit {
            let cid = asset.spec.id
            Task { [weak self] in
                guard let self else { return }
                do {
                    let status = try await pod.waitContainer(cid)
                    self.lock.withLock {
                        self.containerStatuses[cid] = ContainerStatusEntry(
                            state: "terminated",
                            exitCode: status.exitCode,
                            reason: ""
                        )
                    }
                    self.logger.info("container exited", metadata: [
                        "id": .string(cid),
                        "exit_code": "\(status.exitCode)",
                    ])
                } catch {
                    self.lock.withLock {
                        self.containerStatuses[cid] = ContainerStatusEntry(
                            state: "terminated",
                            exitCode: -1,
                            reason: "\(error)"
                        )
                    }
                    self.logger.warning("container wait error", metadata: [
                        "id": .string(cid),
                        "error": "\(error)",
                    ])
                }
                // 全本体コンテナが terminated になったか確認し、なっていれば VM を停止する
                let allDone = self.lock.withLock {
                    appContainerIDs.allSatisfy { id in
                        self.containerStatuses[id]?.state == "terminated"
                    }
                }
                if allDone {
                    self.logger.info("all app containers exited — stopping VM")
                    await self.requestStop(gracePeriodSeconds: 0)
                }
            }
        }

        var resp = ShimV1_CreatePodResponse()
        resp.podUID = request.podUID
        resp.assignedIP = ipStr
        resp.bootTime = now
        return resp
    }

    // MARK: - Volume helpers

    // 全コンテナ横断で per-hostPath の実効 ro を計算する。
    //
    // virtiofs デバイスは同一 hostPath に対して 1 つ作られ ro/rw が共有される。
    // 実効 ro = 「そのボリュームを参照する全コンテナの全マウントが ro のときだけ ro」
    // (union-rw: 1 つでも rw があればデバイスは rw)。
    //
    // 既知制約: per-container ro 指定はゲスト内 bind mount レベルでは強制されない。
    // 共有デバイスが rw な場合、ro 指定のコンテナも技術的には書き込める。
    // ConfigMap/Secret のような単一消費者 volume(全コンテナが ro)は正しく ro になる。
    // 詳細は docs/adr/0009-createpod-sync-model-and-phase-granularity.md を参照。
    private func computeEffectiveRO(
        allSpecs: [ShimV1_ContainerSpec],
        volumes: [ShimV1_VolumeSpec]
    ) -> [String: Bool] {
        let volumeMap = Dictionary(uniqueKeysWithValues: volumes.map { ($0.name, $0) })
        // hostPath → allRO: そのパスを mount する全コンテナが ro か
        var allRO: [String: Bool] = [:]
        for spec in allSpecs {
            for vm in spec.volumeMounts {
                guard let volSpec = volumeMap[vm.name], !volSpec.hostPath.isEmpty else { continue }
                let hostPath = volSpec.hostPath
                let thisRO = vm.readOnly || volSpec.readOnly
                if let existing = allRO[hostPath] {
                    // 1 つでも rw があれば false(rw wins)
                    allRO[hostPath] = existing && thisRO
                } else {
                    allRO[hostPath] = thisRO
                }
            }
        }
        return allRO
    }

    // VolumeMount spec から Mount.share リストを生成する。
    // effectiveRO: computeEffectiveRO の出力。hostPath → デバイスレベルの実効 ro。
    private func buildVolumeMounts(
        containerSpec: ShimV1_ContainerSpec,
        volumes: [ShimV1_VolumeSpec],
        effectiveRO: [String: Bool]
    ) -> [Containerization.Mount] {
        let volumeMap = Dictionary(uniqueKeysWithValues: volumes.map { ($0.name, $0) })
        return containerSpec.volumeMounts.compactMap { vm in
            guard let volSpec = volumeMap[vm.name], !volSpec.hostPath.isEmpty else {
                logger.warning("volume not found or hostPath empty", metadata: ["volume": .string(vm.name)])
                return nil
            }
            // デバイスレベルの ro は全コンテナ横断の実効値を使う
            let deviceRO = effectiveRO[volSpec.hostPath] ?? (vm.readOnly || volSpec.readOnly)
            return Mount.share(
                source: volSpec.hostPath,
                destination: vm.mountPath,
                options: deviceRO ? ["ro"] : []
            )
        }
    }

    // MARK: - resolv.conf 注入

    /// コンテナ内の /etc/resolv.conf に resolv.conf の内容を書き込む。
    /// kanata-probe writefile を execve 直叩きで起動し、内容を stdin で渡す。
    /// sh/printf に依存しないため distroless/scratch イメージでも動作する。
    /// 書き込みに失敗してもコンテナ起動は継続する (best-effort)。
    @available(macOS 26.0, *)
    private func injectResolvConf(pod: LinuxPod, containerID: String, content: String) async {
        guard !content.isEmpty else { return }
        do {
            // stdin ブリッジ: resolv.conf の内容を Data として 1 チャンク流し込む
            let (stdinStream, stdinCont) = AsyncStream<Data>.makeStream()
            if let data = content.data(using: .utf8) {
                stdinCont.yield(data)
            }
            stdinCont.finish()
            let stdinReader = GRPCStdinReader(stream: stdinStream)

            let stdoutAcc = DataAccumulator()
            let stderrAcc = DataAccumulator()
            let process = try await pod.execInContainer(
                containerID,
                processID: "resolv-conf-\(UUID().uuidString)"
            ) { config in
                // kanata-probe writefile: stdin の内容を --path に書き込む
                config.arguments = [Self.kanataProbePath, "writefile", "--path", "/etc/resolv.conf"]
                config.stdin = stdinReader
                config.stdout = ClosureWriter { data in stdoutAcc.append(data) }
                config.stderr = ClosureWriter { data in stderrAcc.append(data) }
            }
            try await process.start()
            let status = try await process.wait()
            try await process.delete()
            if status.exitCode != 0 {
                let stderr = String(data: stderrAcc.data, encoding: .utf8) ?? ""
                logger.warning("injectResolvConf: exec failed",
                               metadata: ["container": .string(containerID), "exit": "\(status.exitCode)",
                                          "stderr": .string(stderr.prefix(200).description)])
            } else {
                logger.debug("injectResolvConf: /etc/resolv.conf written",
                             metadata: ["container": .string(containerID)])
            }
        } catch {
            logger.warning("injectResolvConf: exception",
                           metadata: ["container": .string(containerID), "error": "\(error)"])
        }
    }

    /// DNS ポリシーと設定から resolv.conf の内容を生成する。
    ///
    /// dnsPolicy:
    ///   - ClusterFirst / ClusterFirstWithHostNet: clusterDNS (10.96.0.10) を nameserver に追加
    ///   - Default: ホスト resolv.conf を使う (shim 側ではホスト resolv.conf が取得できないため空を返す)
    ///   - None: dnsConfig のみ使用
    ///
    /// dnsConfig による上書き:
    ///   - nameservers が非空なら ClusterFirst であっても追加 nameserver として末尾に追記
    ///   - searches が非空なら生成した search ドメインを上書き
    ///   - options が非空なら options 行に追記
    private func buildResolvConf(dns: ShimV1_DNSConfig, namespace: String) -> String {
        let clusterDNS = dns.clusterDNS.isEmpty ? "10.96.0.10" : dns.clusterDNS
        let clusterDomain = dns.clusterDomain.isEmpty ? "cluster.local" : dns.clusterDomain

        var nameservers: [String] = []
        var searches: [String] = []
        var options: [String] = []

        switch dns.policy {
        case "None":
            nameservers = dns.nameservers
            searches = dns.searches
            options = dns.options
        case "Default":
            // ホスト resolv.conf を使うべきだが shim 側では取得困難なため
            // ClusterFirst と同様にクラスタ DNS を使う (best-effort)
            nameservers = [clusterDNS] + dns.nameservers
            if dns.searches.isEmpty {
                searches = defaultSearchDomains(namespace: namespace, clusterDomain: clusterDomain)
            } else {
                searches = dns.searches
            }
            options = defaultOptions(overrides: dns.options)
        default:  // ClusterFirst / ClusterFirstWithHostNet
            nameservers = [clusterDNS] + dns.nameservers
            if dns.searches.isEmpty {
                searches = defaultSearchDomains(namespace: namespace, clusterDomain: clusterDomain)
            } else {
                searches = dns.searches
            }
            options = defaultOptions(overrides: dns.options)
        }

        var lines: [String] = []
        for ns in nameservers {
            lines.append("nameserver \(ns)")
        }
        if !searches.isEmpty {
            lines.append("search \(searches.joined(separator: " "))")
        }
        if !options.isEmpty {
            lines.append("options \(options.joined(separator: " "))")
        }
        if lines.isEmpty { return "" }
        return lines.joined(separator: "\n") + "\n"
    }

    private func defaultSearchDomains(namespace: String, clusterDomain: String) -> [String] {
        [
            "\(namespace).svc.\(clusterDomain)",
            "svc.\(clusterDomain)",
            clusterDomain,
        ]
    }

    private func defaultOptions(overrides: [String]) -> [String] {
        var opts = overrides
        if !opts.contains(where: { $0.hasPrefix("ndots:") }) {
            opts.insert("ndots:5", at: 0)
        }
        return opts
    }
}

// MARK: - Helpers

struct ShimError: Error, CustomStringConvertible {
    let description: String
    init(_ desc: String) { self.description = desc }
}

// MARK: - DataAccumulator / ClosureWriter (exec 出力バッファ)

final class DataAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var _data = Data()
    func append(_ d: Data) { lock.lock(); defer { lock.unlock() }; _data.append(d) }
    var data: Data { lock.lock(); defer { lock.unlock() }; return _data }
}

final class ClosureWriter: Containerization.Writer, @unchecked Sendable {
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

// VmnetRefBox は VmnetSupport module に移設済み (M23 Stage A)。

func withTimeout<T: Sendable>(
    nanoseconds: UInt64,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: nanoseconds)
            throw CancellationError()
        }
        let result = try await group.next()!
        group.cancelAll()
        return result
    }
}

// MARK: - Concurrency helpers

// non-Sendable な値を単一 Task から使うときに Sendable 境界を渡すためのラッパー。
// 複数 Task から同時アクセスしないことを呼び出し側が保証すること。
final class UncheckedSendableBox<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

// MARK: - Exec I/O Adapters

// stdout/stderr の Data を gRPC response stream に転送するブリッジ。
// Containerization の Writer は同期呼び出しで、RPCWriter は async のため AsyncStream を介する。
enum ExecOutputChunk: Sendable {
    case stdout(Data)
    case stderr(Data)
}

final class ExecOutputBridge: @unchecked Sendable {
    private let cont: AsyncStream<ExecOutputChunk>.Continuation
    let stream: AsyncStream<ExecOutputChunk>

    init() {
        (stream, cont) = AsyncStream<ExecOutputChunk>.makeStream()
    }

    func makeWriter(isStdout: Bool) -> ExecChunkWriter {
        ExecChunkWriter(bridge: self, isStdout: isStdout)
    }

    func yield(_ chunk: ExecOutputChunk) {
        cont.yield(chunk)
    }

    func finish() {
        cont.finish()
    }
}

// Containerization.Writer を実装して ExecOutputBridge に書き込む。
final class ExecChunkWriter: Containerization.Writer, @unchecked Sendable {
    private let bridge: ExecOutputBridge
    private let isStdout: Bool

    init(bridge: ExecOutputBridge, isStdout: Bool) {
        self.bridge = bridge
        self.isStdout = isStdout
    }

    func write(_ data: Data) throws {
        bridge.yield(isStdout ? .stdout(data) : .stderr(data))
    }

    func close() throws {
        // bridge.finish() は process.wait() 完了後に呼ぶ。ここでは何もしない。
    }
}

// gRPC クライアントからの stdin チャンクを Containerization の ReaderStream に変換する。
final class GRPCStdinReader: Containerization.ReaderStream, @unchecked Sendable {
    private let underlying: AsyncStream<Data>

    init(stream: AsyncStream<Data>) {
        self.underlying = stream
    }

    func stream() -> AsyncStream<Data> {
        underlying
    }
}
