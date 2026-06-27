import Foundation
import KanataCore

// MARK: - ResourceMetrics

/// Converts a NodeMetricsSnapshot to Prometheus text format.
///
/// Implemented as pure functions separated from KubeletServer for easy unit testing.
/// Format returned by the /metrics/resource endpoint:
///   Content-Type: text/plain; version=0.0.4
///   Timestamp: Unix milliseconds (appended at the end of each line)
///
/// 5 metrics:
///   node_cpu_usage_seconds_total (counter)
///   node_memory_working_set_bytes (gauge)
///   container_cpu_usage_seconds_total (counter, pod/container/namespace labels)
///   container_memory_working_set_bytes (gauge, pod/container/namespace labels)
///   container_start_time_seconds (gauge, pod/container/namespace labels)
enum ResourceMetrics {
    /// Generates a Prometheus text format string.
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
        for container in snapshot.containers {
            let labels = containerLabels(container)
            lines.append("container_cpu_usage_seconds_total{\(labels)} \(formatDouble(container.cpuUsageSeconds)) \(tsMs)")
        }

        // --- container_memory_working_set_bytes ---
        lines.append("# HELP container_memory_working_set_bytes Current working set of the container in bytes")
        lines.append("# TYPE container_memory_working_set_bytes gauge")
        for container in snapshot.containers {
            let labels = containerLabels(container)
            lines.append("container_memory_working_set_bytes{\(labels)} \(container.memoryWorkingSetBytes) \(tsMs)")
        }

        // --- container_start_time_seconds ---
        lines.append("# HELP container_start_time_seconds Start time of the container since unix epoch in seconds")
        lines.append("# TYPE container_start_time_seconds gauge")
        for container in snapshot.containers {
            let labels = containerLabels(container)
            let startSec = formatDouble(container.startTime.timeIntervalSince1970)
            lines.append("container_start_time_seconds{\(labels)} \(startSec) \(tsMs)")
        }

        // End with a trailing newline
        lines.append("")
        return lines.joined(separator: "\n")
    }

    // MARK: - Private helpers

    /// Generates the container label string.
    /// Escapes `"`, `\`, and newlines within label values.
    private static func containerLabels(_ container: PodContainerMetrics) -> String {
        let ns = escapeLabel(container.namespace)
        let pod = escapeLabel(container.podName)
        let containerName = escapeLabel(container.containerName)
        return "namespace=\"\(ns)\",pod=\"\(pod)\",container=\"\(containerName)\""
    }

    /// Prometheus label value escaping: `\` → `\\`, `"` → `\"`, `\n` → `\n`
    static func escapeLabel(_ string: String) -> String {
        string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    /// Converts a Double to Prometheus text format (up to 9 decimal places).
    private static func formatDouble(_ value: Double) -> String {
        // Integer values use integer notation; decimals use up to 9 digits (trailing zeros removed)
        if value == value.rounded() && !value.isInfinite {
            return String(format: "%.1f", value)
        }
        // Preserve significant digits while removing trailing zeros
        var string = String(format: "%.9f", value)
        while string.hasSuffix("0") { string.removeLast() }
        if string.hasSuffix(".") { string += "0" }
        return string
    }
}
