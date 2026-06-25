import Foundation

// MARK: - PodContainerMetrics

/// Instantaneous metrics for a single container.
///
/// Used for the ResourceMetrics that KubeletServer returns at the /metrics/resource endpoint.
/// Implemented by PodRuntime (vm-track) and consumed by KubeletServer (k8s-track).
/// Placed in KanataCore to avoid a circular dependency between the two tracks.
public struct PodContainerMetrics: Sendable {
    public let namespace: String
    public let podName: String
    public let podUID: String
    public let containerName: String
    /// Cumulative CPU usage consumed by the container (seconds).
    public let cpuUsageSeconds: Double
    /// Memory Working Set of the container (bytes).
    public let memoryWorkingSetBytes: UInt64
    /// Start time of the container.
    public let startTime: Date

    public init(
        namespace: String,
        podName: String,
        podUID: String,
        containerName: String,
        cpuUsageSeconds: Double,
        memoryWorkingSetBytes: UInt64,
        startTime: Date
    ) {
        self.namespace = namespace
        self.podName = podName
        self.podUID = podUID
        self.containerName = containerName
        self.cpuUsageSeconds = cpuUsageSeconds
        self.memoryWorkingSetBytes = memoryWorkingSetBytes
        self.startTime = startTime
    }
}

// MARK: - NodeMetricsSnapshot

/// A snapshot combining node-wide and per-container metrics from a single collection pass.
public struct NodeMetricsSnapshot: Sendable {
    /// Cumulative CPU usage for the node (seconds).
    public let nodeCPUUsageSeconds: Double
    /// Memory Working Set for the node (bytes).
    public let nodeMemoryWorkingSetBytes: UInt64
    /// Time at which the snapshot was taken.
    public let timestamp: Date
    /// Metrics for all containers running at the time of this snapshot.
    public let containers: [PodContainerMetrics]

    public init(
        nodeCPUUsageSeconds: Double,
        nodeMemoryWorkingSetBytes: UInt64,
        timestamp: Date,
        containers: [PodContainerMetrics]
    ) {
        self.nodeCPUUsageSeconds = nodeCPUUsageSeconds
        self.nodeMemoryWorkingSetBytes = nodeMemoryWorkingSetBytes
        self.timestamp = timestamp
        self.containers = containers
    }
}

// MARK: - MetricsProvider

/// Protocol for collecting node and container resource metrics.
///
/// Implemented by PodRuntimeImpl and called by KubeletServer's /metrics/resource handler.
/// Placed in KanataCore to avoid a circular dependency between PodRuntime and KubeletServer.
public protocol MetricsProvider: Sendable {
    /// Collects and returns a current snapshot of node and container metrics.
    ///
    /// - Parameter forNode: When non-empty, only containers whose pod is scheduled on this node
    ///   are included. This prevents duplicate pod points when multiple KubeletServers (one per
    ///   node) share a single PodRuntimeImpl instance. Empty string disables filtering
    ///   (backward-compatible default for single-node setups).
    func collectMetrics(forNode: String) async -> NodeMetricsSnapshot
}
