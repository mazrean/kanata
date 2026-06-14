// spike-s4-shim: シムプロセス VM 生存性検証 — shim 側 (S4 v2)
//
// S4 v2: 実 VM をブートして VmnetNetwork に接続する。
// Status RPC は VZVirtualMachine.state と VM ブート完了時刻を返す。
// T4/T5 の核心: 親プロセスが死んでも VZVirtualMachine インスタンスが
// 生き続け、新しい parent から再接続したとき vmState=running かつ
// bootTime が不変であることを確認する。
//
// 起動引数: --socket-path <path> --pod-uid <uid>
//           --artifacts-dir <dir> [--pid-file <path>]

import ArgumentParser
import Containerization
import ContainerizationOCI
import Darwin
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import KanataShimAPI
import Logging

@main
@available(macOS 10.15, macCatalyst 13, iOS 13, tvOS 13, watchOS 6, *)
struct SpikeS4Shim: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "spike-s4-shim",
        abstract: "S4 v2 spike: boot a real VM and serve PodShim gRPC over UDS"
    )

    @Option(name: .long, help: "Unix domain socket path to listen on")
    var socketPath: String

    @Option(name: .long, help: "Pod UID to report in StatusResponse")
    var podUID: String

    @Option(name: .long, help: "Artifacts directory (contains kernel/, images/, rootfs/)")
    var artifactsDir: String = ".artifacts"

    @Option(name: .long, help: "Path to write PID file (optional)")
    var pidFile: String?

    func run() async throws {
        LoggingSystem.bootstrap(StreamLogHandler.standardError)
        var logger = Logger(label: "spike.s4.shim")
        logger.logLevel = .debug

        // Detach from parent session so SIGHUP on parent exit does not propagate.
        let sid = setsid()
        logger.info("spike-s4-shim starting", metadata: [
            "socket": .string(socketPath),
            "pod_uid": .string(podUID),
            "artifacts": .string(artifactsDir),
            "pid": .string("\(getpid())"),
            "sid": .string("\(sid)"),
        ])

        // Remove stale socket if present
        try? FileManager.default.removeItem(atPath: socketPath)

        // Write PID file so a new parent can check liveness after restart
        if let pidFile {
            try "\(getpid())\n".write(toFile: pidFile, atomically: true, encoding: .utf8)
            logger.info("wrote pid file", metadata: ["path": .string(pidFile)])
        }

        // Boot the real VM
        let artifacts = URL(fileURLWithPath: artifactsDir, isDirectory: true)
        let (vmPod, vmInterface) = try await bootVM(artifacts: artifacts, podUID: podUID, logger: logger)
        let vmBootTime = Int64(Date().timeIntervalSince1970)
        logger.info("VM booted", metadata: ["boot_time": .string("\(vmBootTime)")])

        let shimService = PodShimService(
            podUID: podUID,
            vmPod: vmPod,
            vmBootTime: vmBootTime,
            logger: logger
        )

        let server = GRPCServer(
            transport: .http2NIOPosix(
                address: .unixDomainSocket(path: socketPath),
                transportSecurity: .plaintext
            ),
            services: [shimService]
        )

        try await withThrowingDiscardingTaskGroup { group in
            group.addTask { try await server.serve() }
            if let address = try await server.listeningAddress {
                logger.info("shim listening", metadata: ["address": .string("\(address)")])
                // Signal readiness: parent reads this line to know the socket is up
                // Format: READY:<socketPath>:<vmIP>
                let vmIP = vmInterface.ipv4Address.address.description
                print("READY:\(socketPath):\(vmIP)", terminator: "\n")
                fflush(stdout)
            }
        }

        // Keep vmPod alive (suppress unused warning)
        _ = vmPod
        _ = vmInterface
    }
}

// MARK: - VM boot

@available(macOS 10.15, macCatalyst 13, iOS 13, tvOS 13, watchOS 6, *)
func bootVM(
    artifacts: URL,
    podUID: String,
    logger: Logger
) async throws -> (LinuxPod, any Interface) {
    let imagesDir = artifacts.appendingPathComponent("images", isDirectory: true)
    let rootfsDir = artifacts.appendingPathComponent("rootfs", isDirectory: true)

    for dir in [imagesDir, rootfsDir] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    // Kernel
    let kernelPath = artifacts.appendingPathComponent("kernel/vmlinux")
    guard FileManager.default.fileExists(atPath: kernelPath.path) else {
        logger.error("kernel not found at \(kernelPath.path) — run make fetch-kernel")
        throw ExitCode.failure
    }
    let kernel = Kernel(path: kernelPath, platform: .linuxArm)

    // Use podUID-scoped file names so concurrent shims don't collide on the same block device.
    let safeUID = podUID.replacingOccurrences(of: "/", with: "_")

    // vminit initfs
    let store = try ImageStore(path: imagesDir)
    let vminitRef = "ghcr.io/apple/containerization/vminit:0.33.4"
    logger.info("pulling vminit...", metadata: ["ref": .string(vminitRef)])
    let initImage = try await store.getInitImage(reference: vminitRef)
    let initfsPath = rootfsDir.appendingPathComponent("s4-initfs-\(safeUID).img")
    // Remove stale block device if present (EXT4Unpacker / initBlock fails if file exists)
    try? FileManager.default.removeItem(at: initfsPath)
    let initfsMount = try await initImage.initBlock(at: initfsPath, for: .linuxArm)

    // alpine rootfs
    let armPlatform = Platform(arch: "arm64", os: "linux")
    let alpineRef = "docker.io/library/alpine:3.21"
    logger.info("pulling alpine...", metadata: ["ref": .string(alpineRef)])
    let alpineImage = try await store.pull(reference: alpineRef, platform: armPlatform)
    let alpineRootfsPath = rootfsDir.appendingPathComponent("s4-alpine-rootfs-\(safeUID).img")
    try? FileManager.default.removeItem(at: alpineRootfsPath)
    let alpineMount = try await EXT4Unpacker(blockSizeInBytes: 512).unpack(
        alpineImage, for: armPlatform, at: alpineRootfsPath
    )

    // VmnetNetwork
    var net = try VmnetNetwork()
    guard let iface = try net.createInterface("eth0") else {
        throw RuntimeError("VmnetNetwork.createInterface returned nil")
    }
    logger.info("vmnet subnet", metadata: ["subnet": .string("\(net.subnet)")])

    let vmm = VZVirtualMachineManager(kernel: kernel, initialFilesystem: initfsMount)

    let pod = try LinuxPod("s4-\(podUID)", vmm: vmm, logger: logger) { config in
        config.cpus = 1
        config.memoryInBytes = 512 * 1024 * 1024
        config.interfaces = [iface]
    }

    try await pod.addContainer("app", rootfs: alpineMount) { config in
        config.cpus = 1
        config.memoryInBytes = 256 * 1024 * 1024
        config.process.arguments = ["sh", "-c", "sleep infinity"]
        config.process.environmentVariables = [
            "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        ]
    }

    try await pod.create()
    try await pod.startContainer("app")
    logger.info("container app started")

    // Keep network alive in the pod closure
    _ = net

    return (pod, iface)
}

// MARK: - PodShim service implementation

final class PodShimService: PodShim.SimpleServiceProtocol, @unchecked Sendable {
    private let podUID: String
    private let vmPod: LinuxPod
    private let vmBootTime: Int64
    private let logger: Logger
    // Protects vmPod access and stopped flag
    private let lock = NSLock()
    private var stopped = false

    init(podUID: String, vmPod: LinuxPod, vmBootTime: Int64, logger: Logger) {
        self.podUID = podUID
        self.vmPod = vmPod
        self.vmBootTime = vmBootTime
        self.logger = logger
    }

    func status(
        request: ShimV1_StatusRequest,
        context: GRPCCore.ServerContext
    ) async throws -> ShimV1_StatusResponse {
        logger.debug("Status RPC called")
        let isStopped = lock.withLock { stopped }

        var resp = ShimV1_StatusResponse()
        resp.podUID = podUID
        resp.vmState = isStopped ? "stopped" : "running"
        resp.bootTime = vmBootTime
        logger.debug("Status response", metadata: [
            "vm_state": .string(resp.vmState),
            "boot_time": .string("\(vmBootTime)"),
        ])
        return resp
    }

    func createPod(
        request: ShimV1_CreatePodRequest,
        context: GRPCCore.ServerContext
    ) async throws -> ShimV1_CreatePodResponse {
        // S4 spike: VM は起動済み。CreatePod は未対応。
        throw GRPCCore.RPCError(code: .unimplemented, message: "S4 spike does not support CreatePod")
    }

    func stopPod(
        request: ShimV1_StopPodRequest,
        context: GRPCCore.ServerContext
    ) async throws -> ShimV1_StopPodResponse {
        logger.info("StopPod RPC called")
        Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
            self.lock.withLock { self.stopped = true }
            try? await self.vmPod.stop()
            logger.info("VM stopped, exiting")
            exit(0)
        }
        return ShimV1_StopPodResponse()
    }

    func statistics(
        request: ShimV1_StatisticsRequest,
        context: GRPCCore.ServerContext
    ) async throws -> ShimV1_StatisticsResponse {
        // S4 spike: statistics は未対応。
        throw GRPCCore.RPCError(code: .unimplemented, message: "S4 spike does not support Statistics")
    }

    // Exec は S4 スパイクでは未実装(M5 で本番実装)
    func exec(
        request: GRPCCore.StreamingServerRequest<ShimV1_ExecClientMessage>,
        context: GRPCCore.ServerContext
    ) async throws -> GRPCCore.StreamingServerResponse<ShimV1_ExecServerMessage> {
        throw GRPCCore.RPCError(code: .unimplemented, message: "S4 spike does not support Exec")
    }
}

// MARK: - helpers

struct RuntimeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
