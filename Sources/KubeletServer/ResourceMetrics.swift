import Foundation
import KanataCore

// MARK: - ResourceMetrics

/// NodeMetricsSnapshot → Prometheus テキスト形式変換。
///
/// 純粋関数として実装し、KubeletServer から分離することでユニットテストを容易にする。
/// /metrics/resource エンドポイントが返すフォーマット:
///   Content-Type: text/plain; version=0.0.4
///   タイムスタンプ: Unix ミリ秒 (各行末尾に付与)
///
/// 5 メトリクス:
///   node_cpu_usage_seconds_total (counter)
///   node_memory_working_set_bytes (gauge)
///   container_cpu_usage_seconds_total (counter, pod/container/namespace ラベル)
///   container_memory_working_set_bytes (gauge, pod/container/namespace ラベル)
///   container_start_time_seconds (gauge, pod/container/namespace ラベル)
enum ResourceMetrics {
    /// Prometheus テキスト形式の文字列を生成する。
    static func render(snapshot: NodeMetricsSnapshot) -> String {
        let tsMs = Int64(snapshot.timestamp.timeIntervalSince1970 * 1000)
        var lines: [String] = []

        // --- node_cpu_usage_seconds_total ---
        lines.append("# HELP node_cpu_usage_seconds_total Cumulative cpu time consumed by the node in core-seconds")
        lines.append("# TYPE node_cpu_usage_seconds_total counter")
        lines.append("node_cpu_usage_seconds_total \(formatDouble(snapshot.nodeCPUUsageSeconds)) \(tsMs)")

        // --- node_memory_working_set_bytes ---
        lines.append("# HELP node_memory_working_set_bytes Current working set of the node in bytes")
        lines.append("# TYPE node_memory_working_set_bytes gauge")
        lines.append("node_memory_working_set_bytes \(snapshot.nodeMemoryWorkingSetBytes) \(tsMs)")

        // --- container_cpu_usage_seconds_total ---
        lines.append("# HELP container_cpu_usage_seconds_total Cumulative cpu time consumed by the container in core-seconds")
        lines.append("# TYPE container_cpu_usage_seconds_total counter")
        for c in snapshot.containers {
            let labels = containerLabels(c)
            lines.append("container_cpu_usage_seconds_total{\(labels)} \(formatDouble(c.cpuUsageSeconds)) \(tsMs)")
        }

        // --- container_memory_working_set_bytes ---
        lines.append("# HELP container_memory_working_set_bytes Current working set of the container in bytes")
        lines.append("# TYPE container_memory_working_set_bytes gauge")
        for c in snapshot.containers {
            let labels = containerLabels(c)
            lines.append("container_memory_working_set_bytes{\(labels)} \(c.memoryWorkingSetBytes) \(tsMs)")
        }

        // --- container_start_time_seconds ---
        lines.append("# HELP container_start_time_seconds Start time of the container since unix epoch in seconds")
        lines.append("# TYPE container_start_time_seconds gauge")
        for c in snapshot.containers {
            let labels = containerLabels(c)
            let startSec = formatDouble(c.startTime.timeIntervalSince1970)
            lines.append("container_start_time_seconds{\(labels)} \(startSec) \(tsMs)")
        }

        // 末尾改行で終わる
        lines.append("")
        return lines.joined(separator: "\n")
    }

    // MARK: - Private helpers

    /// コンテナラベル文字列を生成する。
    /// ラベル値内の `"`, `\`, 改行をエスケープする。
    private static func containerLabels(_ c: PodContainerMetrics) -> String {
        let ns        = escapeLabel(c.namespace)
        let pod       = escapeLabel(c.podName)
        let container = escapeLabel(c.containerName)
        return "namespace=\"\(ns)\",pod=\"\(pod)\",container=\"\(container)\""
    }

    /// Prometheus ラベル値エスケープ: `\` → `\\`, `"` → `\"`, `\n` → `\n`
    static func escapeLabel(_ s: String) -> String {
        s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    /// Double を Prometheus テキスト形式 (小数点以下 9 桁) に変換する。
    private static func formatDouble(_ v: Double) -> String {
        // 整数値なら整数表記、小数なら最大 9 桁 (末尾ゼロ除去)
        if v == v.rounded() && !v.isInfinite {
            return String(format: "%.1f", v)
        }
        // 有効桁を保ちつつ末尾ゼロを除去
        var s = String(format: "%.9f", v)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s += "0" }
        return s
    }
}
