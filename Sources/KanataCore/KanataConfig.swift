import Foundation
import Logging

// MARK: - kanataVersion

/// Kanata version string — used for nodeInfo.kubeletVersion.
public let kanataVersion = "v0.1.0-m1"

// MARK: - KanataConfig

/// Startup configuration for the kanata node agent.
///
/// Passed via CLI flags (ArgumentParser). Shared as a `Sendable` value across
/// all components that need node identity or API server coordinates.
public struct KanataConfig: Sendable {
    /// Kubernetes node name this agent registers as.
    /// Defaults to the machine hostname.
    public let nodeName: String

    /// Path to the kubeconfig file used to reach the API server.
    /// Defaults to `~/.kube/config`.
    public let kubeconfigPath: String

    /// TCP port the kubelet HTTPS server listens on.
    /// Must match the port registered in the Node object so the apiserver can reach it.
    public let kubeletPort: Int

    /// Number of CPU cores reserved for node overhead (subtracted from allocatable).
    public let reservedCPUs: Int

    /// Bytes of memory reserved for node overhead (subtracted from allocatable).
    public let reservedMemoryBytes: Int64

    /// Directory to watch for static pod manifests. nil = static pod feature disabled.
    public let staticPodPath: String?

    public init(
        nodeName: String,
        kubeconfigPath: String,
        kubeletPort: Int = 10250,
        reservedCPUs: Int = 0,
        reservedMemoryBytes: Int64 = 0,
        staticPodPath: String? = nil
    ) {
        self.nodeName = nodeName
        self.kubeconfigPath = kubeconfigPath
        self.kubeletPort = kubeletPort
        self.reservedCPUs = reservedCPUs
        self.reservedMemoryBytes = reservedMemoryBytes
        self.staticPodPath = staticPodPath
    }
}

// MARK: - Default values

extension KanataConfig {
    /// Creates a config with production defaults.
    /// - Parameters:
    ///   - nodeName: Node name — defaults to `hostname(3)`.
    ///   - kubeconfigPath: kubeconfig path — defaults to `~/.kube/config`.
    ///   - kubeletPort: kubelet port — defaults to 10250.
    ///   - reservedCPUs: CPU cores reserved — defaults to 0.
    ///   - reservedMemoryBytes: Memory reserved in bytes — defaults to 0.
    public static func withDefaults(
        nodeName: String? = nil,
        kubeconfigPath: String? = nil,
        kubeletPort: Int = 10250,
        reservedCPUs: Int = 0,
        reservedMemoryBytes: Int64 = 0,
        staticPodPath: String? = nil
    ) -> KanataConfig {
        let resolvedName = nodeName ?? ProcessInfo.processInfo.hostName
        let resolvedKubeconfig =
            kubeconfigPath
            ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".kube/config").path
        return KanataConfig(
            nodeName: resolvedName,
            kubeconfigPath: resolvedKubeconfig,
            kubeletPort: kubeletPort,
            reservedCPUs: reservedCPUs,
            reservedMemoryBytes: reservedMemoryBytes,
            staticPodPath: staticPodPath
        )
    }
}

// MARK: - Logging bootstrap

/// Bootstrap swift-log for the kanata agent.
///
/// Call once at process startup before creating any `Logger` instances.
/// In debug builds the log level defaults to `.debug`; in release it defaults to `.info`.
/// Pass `logLevel` to override.
public func bootstrapLogging(logLevel: Logger.Level? = nil) {
    let effectiveLevel: Logger.Level
    if let override = logLevel {
        effectiveLevel = override
    } else {
        #if DEBUG
            effectiveLevel = .debug
        #else
            effectiveLevel = .info
        #endif
    }
    LoggingSystem.bootstrap { label in
        var handler = StreamLogHandler.standardOutput(label: label)
        handler.logLevel = effectiveLevel
        return handler
    }
}
