import ArgumentParser
import KanataCore
import KanataShimAPI
import Logging

@main
struct KanataPodShim: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "kanata-pod-shim",
        abstract: "Supervisor process for a single Pod VM. Communicates with kanata via UDS gRPC."
    )

    @Option(help: "Path to the Unix domain socket for IPC with kanata.")
    var socketPath: String

    @Option(help: "Pod UID this shim manages.")
    var podUID: String

    @Option(help: "Path to the Linux kernel image.")
    var kernelPath: String = ".artifacts/kernel/vmlinux"

    mutating func run() async throws {
        LoggingSystem.bootstrap(StreamLogHandler.standardError)
        let logger = Logger(label: "kanata.shim")
        logger.info("kanata-pod-shim starting",
                    metadata: ["pod": "\(podUID)", "socket": "\(socketPath)"])

        let env = bootEnvironment(kernelPath: kernelPath, logger: logger)
        logger.info("boot environment ready", metadata: ["kernel": "\(env.kernelPath)"])

        // VM lifecycle + gRPC server implementation added in S4.
        logger.info("stub mode — exiting (full implementation in S4)")
    }
}
