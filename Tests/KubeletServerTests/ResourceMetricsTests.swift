import Foundation
import KanataCore
import Testing

@testable import KubeletServer

@Suite("ResourceMetrics")
struct ResourceMetricsTests {

    // MARK: - 固定スナップショット

    /// 固定スナップショット: コンテナ 2 件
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

    // MARK: - HELP / TYPE ヘッダ

    @Test("5 メトリクスの HELP 行がすべて含まれる")
    func helpLines() {
        let out = ResourceMetrics.render(snapshot: makeSnapshot())
        #expect(out.contains("# HELP node_cpu_usage_seconds_total"))
        #expect(out.contains("# HELP node_memory_working_set_bytes"))
        #expect(out.contains("# HELP container_cpu_usage_seconds_total"))
        #expect(out.contains("# HELP container_memory_working_set_bytes"))
        #expect(out.contains("# HELP container_start_time_seconds"))
    }

    @Test("5 メトリクスの TYPE 行がすべて含まれる")
    func typeLines() {
        let out = ResourceMetrics.render(snapshot: makeSnapshot())
        #expect(out.contains("# TYPE node_cpu_usage_seconds_total counter"))
        #expect(out.contains("# TYPE node_memory_working_set_bytes gauge"))
        #expect(out.contains("# TYPE container_cpu_usage_seconds_total counter"))
        #expect(out.contains("# TYPE container_memory_working_set_bytes gauge"))
        #expect(out.contains("# TYPE container_start_time_seconds gauge"))
    }

    // MARK: - タイムスタンプ (ms)

    @Test("各行末尾に Unix ミリ秒タイムスタンプが付く")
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

    // MARK: - ノードメトリクス値

    @Test("node_cpu_usage_seconds_total の値が正しい")
    func nodeCPUValue() {
        let out = ResourceMetrics.render(snapshot: makeSnapshot())
        // 123.456 → "123.456000000" の末尾ゼロ除去後 "123.456"
        #expect(out.contains("node_cpu_usage_seconds_total 123.456 "))
    }

    @Test("node_memory_working_set_bytes の値が正しい")
    func nodeMemoryValue() {
        let out = ResourceMetrics.render(snapshot: makeSnapshot())
        #expect(out.contains("node_memory_working_set_bytes 2048000000 "))
    }

    // MARK: - コンテナラベル

    @Test("container_cpu_usage_seconds_total にラベルが付く")
    func containerCPULabels() {
        let out = ResourceMetrics.render(snapshot: makeSnapshot())
        #expect(out.contains("container_cpu_usage_seconds_total{namespace=\"default\",pod=\"web-abc\",container=\"nginx\"}"))
        #expect(out.contains("container_cpu_usage_seconds_total{namespace=\"kube-system\",pod=\"coredns-xyz\",container=\"coredns\"}"))
    }

    @Test("container_memory_working_set_bytes にラベルと値が付く")
    func containerMemoryValue() {
        let out = ResourceMetrics.render(snapshot: makeSnapshot())
        #expect(out.contains("container_memory_working_set_bytes{namespace=\"default\",pod=\"web-abc\",container=\"nginx\"} 134217728 "))
        #expect(out.contains("container_memory_working_set_bytes{namespace=\"kube-system\",pod=\"coredns-xyz\",container=\"coredns\"} 67108864 "))
    }

    @Test("container_start_time_seconds にラベルと値が付く")
    func containerStartTime() {
        let out = ResourceMetrics.render(snapshot: makeSnapshot())
        // start1 = 1_699_999_000.0 → "1699999000.0"
        #expect(out.contains("container_start_time_seconds{namespace=\"default\",pod=\"web-abc\",container=\"nginx\"} 1699999000.0 "))
        // start2 = 1_699_999_500.0 → "1699999500.0"
        #expect(out.contains("container_start_time_seconds{namespace=\"kube-system\",pod=\"coredns-xyz\",container=\"coredns\"} 1699999500.0 "))
    }

    // MARK: - CPU 秒換算 (小数値)

    @Test("container_cpu の小数値が正しく変換される")
    func containerCPUDecimal() {
        let out = ResourceMetrics.render(snapshot: makeSnapshot())
        // 0.123_456_789 → "0.123456789"
        #expect(out.contains("container_cpu_usage_seconds_total{namespace=\"kube-system\",pod=\"coredns-xyz\",container=\"coredns\"} 0.123456789 "))
    }

    // MARK: - 空スナップショット (コンテナなし)

    @Test("コンテナなしのとき container 行が出力されない")
    func emptyContainers() {
        let ts = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = NodeMetricsSnapshot(
            nodeCPUUsageSeconds: 50.0,
            nodeMemoryWorkingSetBytes: 512_000_000,
            timestamp: ts,
            containers: []
        )
        let out = ResourceMetrics.render(snapshot: snapshot)

        // node 行は出力される
        #expect(out.contains("node_cpu_usage_seconds_total 50.0 "))
        #expect(out.contains("node_memory_working_set_bytes 512000000 "))

        // container 行は出力されない
        #expect(!out.contains("container_cpu_usage_seconds_total{"))
        #expect(!out.contains("container_memory_working_set_bytes{"))
        #expect(!out.contains("container_start_time_seconds{"))
    }

    // MARK: - ラベルエスケープ

    @Test("ラベル値の二重引用符がエスケープされる")
    func escapeLabelDoubleQuote() {
        let escaped = ResourceMetrics.escapeLabel("pod\"name")
        #expect(escaped == "pod\\\"name")
    }

    @Test("ラベル値のバックスラッシュがエスケープされる")
    func escapeLabelBackslash() {
        let escaped = ResourceMetrics.escapeLabel("path\\to")
        #expect(escaped == "path\\\\to")
    }

    @Test("ラベル値の改行がエスケープされる")
    func escapeLabelNewline() {
        let escaped = ResourceMetrics.escapeLabel("line1\nline2")
        #expect(escaped == "line1\\nline2")
    }

    @Test("エスケープが必要な名前を持つコンテナのラベルが正しく出力される")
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
