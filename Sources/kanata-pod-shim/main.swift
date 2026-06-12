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
    private var containerID: String = ""
    private var containerState: String = "waiting"
    private var containerExitCode: Int32 = 0
    private var containerReason: String = ""
    // vmnet_network_ref を生存させる
    private var vmnetRef: VmnetRefBox?
    // createPod の完了を待つ continuation
    private var createPodContinuation: CheckedContinuation<ShimV1_CreatePodResponse, Error>?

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
        ])

        lock.withLock {
            vmState = .starting
            assignedIP = request.assignedIP
            containerID = request.container?.id ?? "app"
            containerState = "waiting"
        }

        do {
            let resp = try await bootVM(request: request)
            return resp
        } catch {
            lock.withLock { vmState = .stopped; containerState = "terminated"; containerReason = "\(error)" }
            logger.error("CreatePod failed", metadata: ["error": "\(error)"])
            throw error
        }
    }

    // MARK: - Status

    func status(
        request: ShimV1_StatusRequest,
        context: GRPCCore.ServerContext
    ) async throws -> ShimV1_StatusResponse {
        let (state, bt, ip, cid, cstate, exitCode, reason) = lock.withLock {
            (vmState.rawValue, bootTime, assignedIP, containerID,
             containerState, containerExitCode, containerReason)
        }

        var resp = ShimV1_StatusResponse()
        resp.podUID = podUID
        resp.vmState = state
        resp.bootTime = bt
        resp.assignedIP = ip

        if !cid.isEmpty {
            var cs = ShimV1_ContainerStatus()
            cs.id = cid
            cs.state = cstate
            cs.exitCode = exitCode
            cs.reason = reason
            resp.containers = [cs]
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
        lock.withLock { vmState = .stopped; containerState = "terminated" }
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

        // --- OCI イメージ pull ---
        let store = try ImageStore(path: imagesDir)
        let vminitRef = "ghcr.io/apple/containerization/vminit:0.33.4"
        logger.info("pulling vminit...")
        let initImage = try await store.getInitImage(reference: vminitRef)

        let armPlatform = Platform(arch: "arm64", os: "linux")
        let rawImageRef = (request.container?.image).flatMap { $0.isEmpty ? nil : $0 } ?? "docker.io/library/alpine:3.21"
        // containerization の ImageStore は完全修飾 OCI 参照(domain/name:tag)を要求する。
        // Kubernetes の image フィールドは docker Hub shorthand("nginx:1.27-alpine" 等)を許すため正規化する。
        let imageRef = normalizeImageReference(rawImageRef)
        logger.info("pulling container image", metadata: ["ref": .string(imageRef)])
        let containerImage = try await store.pull(reference: imageRef, platform: armPlatform)

        // --- ブロックデバイス作成 ---
        let safeUID = request.podUID.replacingOccurrences(of: "/", with: "_")
        let initfsPath = rootfsDir.appendingPathComponent("shim-initfs-\(safeUID).img")
        let rootfsPath = request.rootfsPath.isEmpty
            ? rootfsDir.appendingPathComponent("shim-rootfs-\(safeUID).img").path
            : request.rootfsPath
        try? FileManager.default.removeItem(at: initfsPath)
        try? FileManager.default.removeItem(atPath: rootfsPath)

        let initfsMount = try await initImage.initBlock(at: initfsPath, for: .linuxArm)
        let rootfsMount = try await EXT4Unpacker(blockSizeInBytes: 512).unpack(
            containerImage, for: armPlatform, at: URL(fileURLWithPath: rootfsPath)
        )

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

        let spec = request.container
        let cid = spec.flatMap { $0.id.isEmpty ? nil : $0.id } ?? "app"
        let cargs: [String] = (spec?.command ?? []) + (spec?.args ?? [])

        // command/args が空なら OCI イメージのデフォルト Entrypoint+Cmd を使う。
        // これにより nginx:alpine 等が command を指定しなくても正しく起動できる。
        let finalArgs: [String]
        if cargs.isEmpty {
            let ociConfig = try await containerImage.config(for: armPlatform)
            let entrypoint = ociConfig.config?.entrypoint ?? []
            let cmd = ociConfig.config?.cmd ?? []
            let defaultArgs = entrypoint + cmd
            finalArgs = defaultArgs.isEmpty ? ["sh"] : defaultArgs
        } else {
            finalArgs = cargs
        }

        // env: K8s から渡された env があればそれを使い、PATH だけ保証する。
        let baseEnv = ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"]
        let specEnv: [String] = spec?.env ?? []
        let cenv: [String] = specEnv.isEmpty ? baseEnv : specEnv
        let workingDir = spec?.workingDir ?? ""

        try await pod.addContainer(cid, rootfs: rootfsMount) { config in
            config.process.arguments = finalArgs
            config.process.environmentVariables = cenv
            if !workingDir.isEmpty {
                config.process.workingDirectory = workingDir
            }
        }

        try await pod.create()
        try await pod.startContainer(cid)

        let now = Int64(Date().timeIntervalSince1970)
        lock.withLock {
            vmState = .running
            vmPod = pod
            vmnetRef = refBox
            bootTime = now
            containerState = "running"
        }

        logger.info("VM booted", metadata: [
            "vm": .string(vmName),
            "ip": .string(ipStr),
            "boot_time": "\(now)",
        ])

        // コンテナ PID 1 の終了を waitContainer で監視する。
        // 旧実装の `execInContainer + sh -c wait` は exec した sh の子プロセスがいないため
        // 即 exit 0 になり、PID 1 の終了を検出できなかった。
        Task { [weak self] in
            guard let self else { return }
            do {
                let status = try await pod.waitContainer(cid)
                self.lock.withLock {
                    self.containerState = "terminated"
                    self.containerExitCode = status.exitCode
                }
                self.logger.info("container exited", metadata: [
                    "id": .string(cid),
                    "exit_code": "\(status.exitCode)",
                ])
            } catch {
                self.lock.withLock {
                    self.containerState = "terminated"
                    self.containerReason = "\(error)"
                }
                self.logger.warning("container wait error", metadata: ["error": "\(error)"])
            }
        }

        var resp = ShimV1_CreatePodResponse()
        resp.podUID = request.podUID
        resp.assignedIP = ipStr
        resp.bootTime = now
        return resp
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
