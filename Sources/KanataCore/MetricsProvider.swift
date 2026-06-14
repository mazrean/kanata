import Foundation

// MARK: - PodContainerMetrics

/// 単一コンテナの瞬時メトリクス。
///
/// KubeletServer が /metrics/resource エンドポイントで返す ResourceMetrics に使う。
/// PodRuntime(vm-track) が実装し、KubeletServer(k8s-track) が消費する。
/// KanataCore に置くことで両 track 間の循環依存を回避する。
public struct PodContainerMetrics: Sendable {
    public let namespace: String
    public let podName: String
    public let podUID: String
    public let containerName: String
    /// コンテナが消費した累積 CPU 使用量 (秒)。
    public let cpuUsageSeconds: Double
    /// コンテナのメモリ Working Set (バイト)。
    public let memoryWorkingSetBytes: UInt64
    /// コンテナの起動時刻。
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

/// ノード全体と全コンテナのメトリクスを 1 回の収集にまとめたスナップショット。
public struct NodeMetricsSnapshot: Sendable {
    /// ノードの累積 CPU 使用量 (秒)。
    public let nodeCPUUsageSeconds: Double
    /// ノードのメモリ Working Set (バイト)。
    public let nodeMemoryWorkingSetBytes: UInt64
    /// スナップショット採取時刻。
    public let timestamp: Date
    /// この時点で稼働中の全コンテナのメトリクス。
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

/// ノードおよびコンテナのリソースメトリクスを収集するプロトコル。
///
/// PodRuntimeImpl が実装し、KubeletServer の /metrics/resource ハンドラが呼び出す。
/// KanataCore に置くことで PodRuntime ↔ KubeletServer の循環依存を回避する。
public protocol MetricsProvider: Sendable {
    /// 現時点のノード+コンテナメトリクスを収集して返す。
    func collectMetrics() async -> NodeMetricsSnapshot
}
