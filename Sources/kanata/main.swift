import ArgumentParser
import Foundation
import KanataCore
import KubeletServer
import Logging
import NodeController
import PodController
import PodRuntime
import SwiftkubeClient

@main
struct Kanata: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "kanata",
        abstract: "macOS Kubernetes node agent — runs Pods as lightweight Linux VMs."
    )

    @Option(help: "Path to the Linux kernel image.")
    var kernelPath: String = ".artifacts/kernel/vmlinux"

    @Option(help: "Node name to register with the cluster.")
    var nodeName: String = ProcessInfo.processInfo.hostName

    @Option(help: "Path to kubeconfig file.")
    var kubeconfig: String = "\(NSHomeDirectory())/.kube/config"

    @Option(help: "kubelet HTTPS port.")
    var kubeletPort: Int = 10250

    @Option(help: "Kubernetes context name (empty = current context).")
    var kubeContext: String = ""

    @Option(help: "Path to kanata-pod-shim binary (default: same dir as kanata).")
    var shimBinary: String = ""

    @Option(help: "Directory for OCI image cache and rootfs images.")
    var artifactsDir: String = ".artifacts"

    // デフォルトは ~/.kanata/run (非 root で書ける)。M8 launchd 化後は /var/run/kanata に変更。
    @Option(help: "Run directory for shim sockets and PID files (default: ~/.kanata/run).")
    var runDir: String = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.kanata/run"

    @Option(help: "vmnet subnet base address for Pod IPs (e.g. 192.168.200.0).")
    var podSubnet: String = "192.168.200.0"

    @Option(help: "Launchd Mach service name for kanata-netd.")
    var netdService: String = "io.kanata.netd"

    mutating func run() async throws {
        bootstrapLogging()
        let logger = Logger(label: "kanata")
        logger.info("kanata \(kanataVersion) starting", metadata: ["node": .string(nodeName)])

        guard let kubeClient = KubernetesClient(
            kubeConfig: try KubeConfig.from(url: URL(fileURLWithPath: kubeconfig)),
            contextName: kubeContext.isEmpty ? nil : kubeContext
        ) else {
            logger.error("KubernetesClient init failed")
            throw ExitCode(1)
        }
        defer { try? kubeClient.syncShutdown() }

        let kanataConfig = KanataConfig(
            nodeName: nodeName,
            kubeconfigPath: kubeconfig,
            kubeletPort: kubeletPort
        )
        let rawRestClient = try KubernetesRawRestClient(
            config: kubeClient.config,
            logger: logger
        )
        let nodeController = NodeController(
            config: kanataConfig,
            nodeClient: kubeClient,
            leaseClient: kubeClient,
            rawRestClient: rawRestClient,
            logger: logger
        )

        // shimBinary が空の場合は kanata と同ディレクトリの kanata-pod-shim を使う
        let resolvedShimBinary: String
        if shimBinary.isEmpty {
            let execDir = URL(fileURLWithPath: CommandLine.arguments[0])
                .deletingLastPathComponent().path
            resolvedShimBinary = "\(execDir)/kanata-pod-shim"
        } else {
            resolvedShimBinary = shimBinary
        }
        logger.info("PodRuntime: shim binary", metadata: ["path": .string(resolvedShimBinary)])

        let podRuntime = PodRuntimeImpl(
            shimBinary: resolvedShimBinary,
            kernelPath: kernelPath,
            artifactsDir: artifactsDir,
            netdService: netdService,
            runDir: runDir,
            podSubnet: podSubnet,
            logger: Logger(label: "kanata.runtime")
        )

        let resolver = Resolver(
            configMapClient: kubeClient,
            secretClient: kubeClient,
            runDir: runDir,
            nodeName: nodeName,
            logger: Logger(label: "kanata.resolver")
        )
        let podController = PodController(
            config: kanataConfig,
            podClient: kubeClient,
            eventClient: kubeClient,
            rawRestClient: rawRestClient,
            podRuntime: podRuntime,
            resolver: resolver,
            execRunner: podRuntime,
            restarter: podRuntime,
            logger: Logger(label: "kanata.podcontroller")
        )

        let serverConfig = KubeletServerConfig(port: kubeletPort)
        let kubeletServer = KubeletServer(
            config: serverConfig,
            logger: logger,
            podLogIndex: podController,
            logsBaseDir: runDir,
            execRunner: podRuntime,
            portForwardIndex: podRuntime
        )

        // NodeController / PodController / KubeletServer を並行起動する
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await nodeController.start()
            }
            group.addTask {
                try await podController.start()
            }
            group.addTask {
                try await kubeletServer.start()
            }
            do {
                try await group.next()
                group.cancelAll()
            } catch {
                group.cancelAll()
                logger.error("kanata error: \(error)")
                throw error
            }
        }

        await nodeController.shutdown()
        logger.info("kanata stopped")
    }
}
