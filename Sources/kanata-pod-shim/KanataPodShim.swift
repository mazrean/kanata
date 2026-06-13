// kanata-pod-shim — 単一 Pod VM のスーパバイザプロセス
//
// 起動フロー:
//   1. setsid() でセッション分離
//   2. CreatePod RPC を待機 (gRPC UDS サーバー)
//   3. CreatePod 受信: netd XPC → blob → NATNetworkInterface → LinuxPod ブート
//   4. READY:<socketPath>:<vmIP> を stdout に出力
//   5. Status / StopPod RPC を提供
//   6. SIGTERM → graceful shutdown

import ArgumentParser
import Containerization
import ContainerizationExtras
import ContainerizationOCI
import Darwin
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import KanataShimAPI
import Logging
import NetdXPC
import XPC
import vmnet

@main
@available(macOS 26.0, *)
struct KanataPodShim: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "kanata-pod-shim",
        abstract: "Pod VM supervisor: gRPC UDS server implementing CreatePod/Status/StopPod"
    )

    @Option(help: "Unix domain socket path to listen on")
    var socketPath: String

    @Option(help: "Pod UID this shim manages")
    var podUID: String

    @Option(help: "PID file path (optional)")
    var pidFile: String?

    mutating func run() async throws {
        let logger = makeLogger(label: "kanata.shim")

        let sid = setsid()
        logger.info("kanata-pod-shim starting", metadata: [
            "pid": "\(getpid())",
            "sid": "\(sid)",
            "socket": .string(socketPath),
            "pod_uid": .string(podUID),
        ])

        try? FileManager.default.removeItem(atPath: socketPath)

        if let pidFile {
            try "\(getpid())\n".write(toFile: pidFile, atomically: true, encoding: .utf8)
            logger.debug("pid file written", metadata: ["path": .string(pidFile)])
        }

        let shimService = PodShimService(podUID: podUID, logger: logger)

        let server = GRPCServer(
            transport: .http2NIOPosix(
                address: .unixDomainSocket(path: socketPath),
                transportSecurity: .plaintext
            ),
            services: [shimService]
        )

        // SIGTERM を Swift Concurrency で扱う
        let termTask = Task {
            var sig = sigset_t()
            sigemptyset(&sig)
            sigaddset(&sig, SIGTERM)
            pthread_sigmask(SIG_BLOCK, &sig, nil)
            var received: Int32 = 0
            sigwait(&sig, &received)
            logger.info("SIGTERM received — requesting graceful stop")
            await shimService.requestStop(gracePeriodSeconds: 30)
        }
        defer { termTask.cancel() }

        try await withThrowingDiscardingTaskGroup { group in
            group.addTask { try await server.serve() }
            if let address = try await server.listeningAddress {
                logger.info("shim listening", metadata: ["address": "\(address)"])
                // READY ライン: kanata がここを読んで接続する
                print("READY:\(socketPath):", terminator: "\n")
                fflush(stdout)
            }
        }
    }
}

// MARK: - PodShimService

@available(macOS 26.0, *)
final class PodShimService: PodShim.SimpleServiceProtocol, @unchecked Sendable {
    private let podUID: String
    private let logger: Logger
    private let lock = NSLock()

    // VM lifecycle state (protected by lock)
    private var vmState: VMState = .idle
    private var vmPod: LinuxPod?
    private var bootTime: Int64 = 0
    private var assignedIP: String = ""
    // containerStatuses: id → (state, exitCode, reason)
    private var containerStatuses: [String: ContainerStatusEntry] = [:]
    // vmnet_network_ref を生存させる
    private var vmnetRef: VmnetRefBox?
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

    init(podUID: String, logger: Logger) {
        self.podUID = podUID
        self.logger = logger
    }

    // MARK: - CreatePod

    func createPod(
        request: ShimV1_CreatePodRequest,
        context: GRPCCore.ServerContext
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

    func status(
        request: ShimV1_StatusRequest,
        context: GRPCCore.ServerContext
    ) async throws -> ShimV1_StatusResponse {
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

    // MARK: - StopPod

    func stopPod(
        request: ShimV1_StopPodRequest,
        context: GRPCCore.ServerContext
    ) async throws -> ShimV1_StopPodResponse {
        logger.info("StopPod RPC", metadata: ["grace": "\(request.gracePeriodSeconds)"])
        await requestStop(gracePeriodSeconds: request.gracePeriodSeconds)
        return ShimV1_StopPodResponse()
    }

    // MARK: - Internal

    func requestStop(gracePeriodSeconds: UInt32) async {
        let pod = lock.withLock { () -> LinuxPod? in
            guard vmState == .running || vmState == .starting else { return nil }
            vmState = .stopping
            return vmPod
        }
        guard let pod else {
            lock.withLock { vmState = .stopped }
            exit(0)
            return
        }

        logger.info("stopping VM", metadata: ["grace": "\(gracePeriodSeconds)"])
        try? await withTimeout(nanoseconds: UInt64(gracePeriodSeconds) * 1_000_000_000) {
            try? await pod.stop()
        }
        lock.withLock {
            vmState = .stopped
            for key in containerStatuses.keys {
                if containerStatuses[key]?.state == "running" {
                    containerStatuses[key]?.state = "terminated"
                }
            }
        }
        logger.info("VM stopped — exiting")
        exit(0)
    }

    // MARK: - VM boot

    @available(macOS 26.0, *)
    private func bootVM(request: ShimV1_CreatePodRequest) async throws -> ShimV1_CreatePodResponse {
        // --- netd XPC: blob 取得 ---
        logger.info("connecting to netd", metadata: ["service": .string(request.netdService)])
        let client = NetdClient()
        let blobObj = try await client.getNetworkBlob()
        logger.info("netd blob received")

        // --- vmnet 復元 ---
        var deserStatus: vmnet_return_t = .VMNET_FAILURE
        guard let vmRef = vmnet_network_create_with_serialization(blobObj, &deserStatus),
              deserStatus == .VMNET_SUCCESS
        else {
            logger.error("vmnet_network_create_with_serialization failed: \(deserStatus)")
            throw ShimError("vmnet deserialization failed: \(deserStatus)")
        }
        let refBox = VmnetRefBox(vmRef)
        logger.info("vmnet_network_ref restored")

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
                logger.info("pulling image", metadata: ["ref": .string(imageRef), "container": .string(spec.id)])
                let image = try await store.pull(reference: imageRef, platform: armPlatform)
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
        let ipStr = request.assignedIP  // "192.168.x.y"
        let parts = ipStr.components(separatedBy: ".")
        let subnetBase = parts.prefix(3).joined(separator: ".")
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
                if let criLog {
                    config.process.stdout = criLog.stdoutWriter
                    config.process.stderr = criLog.stderrWriter
                }
            }
        }

        try await pod.create()

        // initContainers を順序実行: 各 init が exit 0 で完了するまで次に進まない
        for asset in assets where asset.isInit {
            let cid = asset.spec.id
            lock.withLock { containerStatuses[cid]?.state = "running" }
            logger.info("starting initContainer", metadata: ["id": .string(cid)])
            try await pod.startContainer(cid)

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
        }

        let now = Int64(Date().timeIntervalSince1970)
        lock.withLock {
            vmState = .running
            vmPod = pod
            vmnetRef = refBox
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
}

// MARK: - Helpers

struct ShimError: Error, CustomStringConvertible {
    let description: String
    init(_ desc: String) { self.description = desc }
}

final class VmnetRefBox: @unchecked Sendable {
    nonisolated(unsafe) let ref: vmnet_network_ref
    init(_ ref: vmnet_network_ref) { self.ref = ref }
}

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

/// Kubernetes の image 参照を containerization の ImageStore が受け入れる
/// 完全修飾 OCI 参照(registry/name:tag)に正規化する。
///
/// ルール(OCI Distribution Spec に準拠):
///   "nginx:1.27-alpine"           → "docker.io/library/nginx:1.27-alpine"
///   "myuser/myapp:latest"         → "docker.io/myuser/myapp:latest"
///   "ghcr.io/foo/bar:v1"          → そのまま(domain あり)
///   "localhost:5000/foo:latest"   → そのまま
func normalizeImageReference(_ ref: String) -> String {
    // タグ/ダイジェスト部分を除いた名前部分を取得
    let nameAndTag: String
    let suffix: String
    if let atIdx = ref.firstIndex(of: "@") {
        nameAndTag = String(ref[ref.startIndex..<atIdx])
        suffix = String(ref[atIdx...])
    } else {
        nameAndTag = ref
        suffix = ""
    }

    // ":" より前の部分でドメインを判断
    let namePart: String
    let tagPart: String
    if let colonIdx = nameAndTag.lastIndex(of: ":") {
        // 最後の ":" の前にスラッシュがあれば、コロンはタグではなくポート番号かもしれないが
        // 通常の OCI 参照では "name:tag" の形式を優先する。
        let beforeColon = String(nameAndTag[nameAndTag.startIndex..<colonIdx])
        let afterColon = String(nameAndTag[nameAndTag.index(after: colonIdx)...])
        // afterColon がポート番号(数字のみ)かどうかを判断
        // "localhost:5000/foo" の "5000" はポート番号なのでスキップ
        if afterColon.allSatisfy({ $0.isNumber }) && !beforeColon.contains("/") {
            // "host:port" 形式(ドメイン+ポートでタグなし) → suffix 追加なし
            namePart = nameAndTag
            tagPart = ""
        } else {
            namePart = beforeColon
            tagPart = ":\(afterColon)"
        }
    } else {
        namePart = nameAndTag
        tagPart = ":latest"
    }

    // ドメインを含むか判断: 最初のコンポーネントに "." か ":" があるか、または "localhost"
    let firstComponent = namePart.split(separator: "/", maxSplits: 1).first.map(String.init) ?? namePart
    let hasDomain = firstComponent.contains(".") ||
                    firstComponent.contains(":") ||
                    firstComponent == "localhost"

    if hasDomain {
        // すでに domain を含む → タグだけ補完
        let base = namePart + (nameAndTag.contains(":") ? "" : tagPart)
        return base + suffix
    }

    // docker Hub の shorthand
    let slashCount = namePart.filter { $0 == "/" }.count
    if slashCount == 0 {
        // "nginx" → "docker.io/library/nginx"
        return "docker.io/library/\(namePart)\(tagPart)\(suffix)"
    } else {
        // "user/image" → "docker.io/user/image"
        return "docker.io/\(namePart)\(tagPart)\(suffix)"
    }
}
