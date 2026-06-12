import ArgumentParser
import Foundation
import KanataCore
import Logging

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

    mutating func run() async throws {
        LoggingSystem.bootstrap(StreamLogHandler.standardError)
        let logger = Logger(label: "kanata")
        logger.info("kanata starting", metadata: ["node": "\(nodeName)"])

        let env = bootEnvironment(kernelPath: kernelPath, logger: logger)
        logger.info("boot environment ready", metadata: ["kernel": "\(env.kernelPath)"])

        // Full service startup implemented in M1.
        logger.info("stub mode — exiting (full implementation in M1)")
    }
}
