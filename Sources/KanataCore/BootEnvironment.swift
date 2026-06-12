import Containerization
import Logging

/// Boot environment configuration resolved once at startup and shared across components.
/// Full implementation in M1; this stub validates the dependency surface compiles.
public struct BootEnvironment: Sendable {
    public let kernelPath: String
    public let logger: Logger

    public init(kernelPath: String, logger: Logger) {
        self.kernelPath = kernelPath
        self.logger = logger
    }
}

/// Resolve the boot environment from the local filesystem layout produced by `make fetch-kernel`.
/// - Parameter kernelPath: Path to the vmlinux binary (default `.artifacts/kernel/vmlinux`).
public func bootEnvironment(
    kernelPath: String = ".artifacts/kernel/vmlinux",
    logger: Logger = Logger(label: "kanata.core")
) -> BootEnvironment {
    BootEnvironment(kernelPath: kernelPath, logger: logger)
}
