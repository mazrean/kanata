import Foundation
import KanataCore
import Testing

@testable import KubeletServer

@Suite("ResourceMetrics")
struct ResourceMetricsTests {

    // MARK: - Fixed snapshot

    /// Fixed snapshot: 2 containers
    private func makeSnapshot() -> NodeMetricsSnapshot {
        let ts = Date(timeIntervalSince1970: 1_700_000_000)
        let start1 = Date(timeIntervalSince1970: 1_699_999_000)
        let start2 = Date(timeIntervalSince1970: 1_699_999_500)
        return NodeMetricsSnapshot(
            nodeCPUUsageSeconds: 123.456,
            nodeMemoryWorkingSetBytes: 2_048_000_000,
            timestamp: ts,
            containers: [
                PodContainerMetrics(
                    namespace: "default",
                    podName: "web-abc",
                    podUID: "uid-1",
                    containerName: "nginx",
                    cpuUsageSeconds: 1.5,
                    memoryWorkingSetBytes: 134_217_728,
                    startTime: start1
                ),
                PodContainerMetrics(
                    namespace: "kube-system",
                    podName: "coredns-xyz",
                    podUID: "uid-2",
                    containerName: "coredns",
                    cpuUsageSeconds: 0.123_456_789,
                    memoryWorkingSetBytes: 67_108_864,
                    startTime: start2
                ),
            ]
        )
    }

    // MARK: - HELP / TYPE headers

    @Test("all HELP lines for 5 metrics are present")
    func helpLines() {
        let out = ResourceMetrics.render(snapshot: makeSnapshot())
        #expect(out.contains("# HELP node_cpu_usage_seconds_total"))
        #expect(out.contains("# HELP node_memory_working_set_bytes"))
        #expect(out.contains("# HELP container_cpu_usage_seconds_total"))
        #expect(out.contains("# HELP container_memory_working_set_bytes"))
        #expect(out.contains("# HELP container_start_time_seconds"))
    }

    @Test("all TYPE lines for 5 metrics are present")
    func typeLines() {
        let out = ResourceMetrics.render(snapshot: makeSnapshot())
        #expect(out.contains("# TYPE node_cpu_usage_seconds_total counter"))
        #expect(out.contains("# TYPE node_memory_working_set_bytes gauge"))
        #expect(out.contains("# TYPE container_cpu_usage_seconds_total counter"))
        #expect(out.contains("# TYPE container_memory_working_set_bytes gauge"))
        #expect(out.contains("# TYPE container_start_time_seconds gauge"))
    }

    // MARK: - Timestamp (ms)

    @Test("each line ends with a Unix millisecond timestamp")
    func millisecondTimestamp() {
        let ts = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = NodeMetricsSnapshot(
            nodeCPUUsageSeconds: 1.0,
            nodeMemoryWorkingSetBytes: 1024,
            timestamp: ts,
            containers: []
        )
        let out = ResourceMetrics.render(snapshot: snapshot)
        // 1_700_000_000 * 1000 = 1700000000000
        #expect(out.contains("node_cpu_usage_seconds_total 1.0 1700000000000"))
        #expect(out.contains("node_memory_working_set_bytes 1024 1700000000000"))
    }

    // MARK: - Node metric values

    @Test("node_cpu_usage_seconds_total value is correct")
    func nodeCPUValue() {
        let out = ResourceMetrics.render(snapshot: makeSnapshot())
        // 123.456 → trailing zeros stripped from "123.456000000" → "123.456"
        #expect(out.contains("node_cpu_usage_seconds_total 123.456 "))
    }

    @Test("node_memory_working_set_bytes value is correct")
    func nodeMemoryValue() {
        let out = ResourceMetrics.render(snapshot: makeSnapshot())
        #expect(out.contains("node_memory_working_set_bytes 2048000000 "))
    }

    // MARK: - Container labels

    @Test("container_cpu_usage_seconds_total has labels")
    func containerCPULabels() {
        let out = ResourceMetrics.render(snapshot: makeSnapshot())
        #expect(out.contains("container_cpu_usage_seconds_total{namespace=\"default\",pod=\"web-abc\",container=\"nginx\"}"))
        #expect(out.contains("container_cpu_usage_seconds_total{namespace=\"kube-system\",pod=\"coredns-xyz\",container=\"coredns\"}"))
    }

    @Test("container_memory_working_set_bytes has labels and value")
    func containerMemoryValue() {
        let out = ResourceMetrics.render(snapshot: makeSnapshot())
        #expect(out.contains("container_memory_working_set_bytes{namespace=\"default\",pod=\"web-abc\",container=\"nginx\"} 134217728 "))
        #expect(out.contains("container_memory_working_set_bytes{namespace=\"kube-system\",pod=\"coredns-xyz\",container=\"coredns\"} 67108864 "))
    }

    @Test("container_start_time_seconds has labels and value")
    func containerStartTime() {
        let out = ResourceMetrics.render(snapshot: makeSnapshot())
        // start1 = 1_699_999_000.0 → "1699999000.0"
        #expect(out.contains("container_start_time_seconds{namespace=\"default\",pod=\"web-abc\",container=\"nginx\"} 1699999000.0 "))
        // start2 = 1_699_999_500.0 → "1699999500.0"
        #expect(out.contains("container_start_time_seconds{namespace=\"kube-system\",pod=\"coredns-xyz\",container=\"coredns\"} 1699999500.0 "))
    }

    // MARK: - CPU seconds conversion (fractional values)

    @Test("fractional value of container_cpu is correctly converted")
    func containerCPUDecimal() {
        let out = ResourceMetrics.render(snapshot: makeSnapshot())
        // 0.123_456_789 → "0.123456789"
        #expect(out.contains("container_cpu_usage_seconds_total{namespace=\"kube-system\",pod=\"coredns-xyz\",container=\"coredns\"} 0.123456789 "))
    }

    // MARK: - Empty snapshot (no containers)

    @Test("no container lines are output when there are no containers")
    func emptyContainers() {
        let ts = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = NodeMetricsSnapshot(
            nodeCPUUsageSeconds: 50.0,
            nodeMemoryWorkingSetBytes: 512_000_000,
            timestamp: ts,
            containers: []
        )
        let out = ResourceMetrics.render(snapshot: snapshot)

        // node lines are output
        #expect(out.contains("node_cpu_usage_seconds_total 50.0 "))
        #expect(out.contains("node_memory_working_set_bytes 512000000 "))

        // container lines are not output
        #expect(!out.contains("container_cpu_usage_seconds_total{"))
        #expect(!out.contains("container_memory_working_set_bytes{"))
        #expect(!out.contains("container_start_time_seconds{"))
    }

    // MARK: - Label escaping

    @Test("double quotes in label values are escaped")
    func escapeLabelDoubleQuote() {
        let escaped = ResourceMetrics.escapeLabel("pod\"name")
        #expect(escaped == "pod\\\"name")
    }

    @Test("backslashes in label values are escaped")
    func escapeLabelBackslash() {
        let escaped = ResourceMetrics.escapeLabel("path\\to")
        #expect(escaped == "path\\\\to")
    }

    @Test("newlines in label values are escaped")
    func escapeLabelNewline() {
        let escaped = ResourceMetrics.escapeLabel("line1\nline2")
        #expect(escaped == "line1\\nline2")
    }

    @Test("labels for a container with names requiring escaping are correctly output")
    func containerWithSpecialCharsInName() {
        let ts = Date(timeIntervalSince1970: 1_700_000_000)
        let start = Date(timeIntervalSince1970: 1_699_999_000)
        let snapshot = NodeMetricsSnapshot(
            nodeCPUUsageSeconds: 0.0,
            nodeMemoryWorkingSetBytes: 0,
            timestamp: ts,
            containers: [
                PodContainerMetrics(
                    namespace: "ns\"1",
                    podName: "pod\\x",
                    podUID: "uid-x",
                    containerName: "c\nname",
                    cpuUsageSeconds: 0.0,
                    memoryWorkingSetBytes: 0,
                    startTime: start
                )
            ]
        )
        let out = ResourceMetrics.render(snapshot: snapshot)
        #expect(out.contains(#"namespace="ns\"1",pod="pod\\x",container="c\nname""#))
    }
}
