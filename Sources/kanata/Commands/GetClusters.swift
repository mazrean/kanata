// Sources/kanata/Commands/GetClusters.swift
//
// kanata get clusters [--json]
// ADR-0021 §C-4: クラスタ一覧表示サブコマンド。

import ArgumentParser
import ClusterManager
import Foundation

/// `kanata get clusters` — 登録済みクラスタ一覧を表示する。
struct GetClusters: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clusters",
        abstract: "List kanata clusters."
    )

    @Flag(name: .long, help: "Output as JSON.")
    var json: Bool = false

    mutating func run() async throws {
        let registry = ClusterRegistry()
        let clusters = try await registry.list()

        if json {
            // JSON 配列として出力
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(clusters)
            print(String(data: data, encoding: .utf8) ?? "[]")
            return
        }

        // テーブル形式出力
        guard !clusters.isEmpty else {
            print("No clusters. Create one with: kanata create cluster <name>")
            return
        }

        // カラム幅計算 (ヘッダーとデータの最大値)
        let nameWidth    = max(4, clusters.map(\.name).map(\.count).max() ?? 4)
        let statusWidth  = max(6, clusters.map { $0.status.rawValue.count }.max() ?? 6)
        let portWidth    = max(12, clusters.map { "\($0.kubeletPort)".count }.max() ?? 12)
        let subnetWidth  = max(6, clusters.map(\.subnet).map(\.count).max() ?? 6)
        let contextWidth = max(7, clusters.map(\.contextName).map(\.count).max() ?? 7)
        let nodesWidth   = max(5, clusters.map { "\($0.nodes.count)".count }.max() ?? 5)

        // 右側にスペースを補って width 文字に揃える。切り詰めない。
        func col(_ s: String, _ w: Int) -> String {
            s.count >= w ? s : s + String(repeating: " ", count: w - s.count)
        }

        // ヘッダー
        let header = col("NAME", nameWidth) + "  " + col("STATUS", statusWidth) + "  " +
            col("KUBELET-PORT", portWidth) + "  " + col("SUBNET", subnetWidth) + "  " +
            col("NODES", nodesWidth) + "  " + col("CONTEXT", contextWidth)
        print(header)

        // 各行
        for cluster in clusters.sorted(by: { $0.name < $1.name }) {
            let row = col(cluster.name, nameWidth) + "  " +
                col(cluster.status.rawValue, statusWidth) + "  " +
                col("\(cluster.kubeletPort)", portWidth) + "  " +
                col(cluster.subnet, subnetWidth) + "  " +
                col("\(cluster.nodes.count)", nodesWidth) + "  " +
                col(cluster.contextName, contextWidth)
            print(row)
        }
    }
}
