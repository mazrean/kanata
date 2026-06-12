import ArgumentParser
import Foundation
import KanataCore
import KubeletServer
import Logging
import NodeController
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

        let serverConfig = KubeletServerConfig(port: kubeletPort)
        let kubeletServer = KubeletServer(config: serverConfig, logger: logger)

        // NodeController を起動してから KubeletServer を並行起動する
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await nodeController.start()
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
