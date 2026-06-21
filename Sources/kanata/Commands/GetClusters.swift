// Sources/kanata/Commands/GetClusters.swift
//
// kanata get clusters [--json]
// ADR-0021 §C-4: Subcommand for listing clusters.

import ArgumentParser
import ClusterManager
import Foundation

/// `kanata get clusters` — Displays the list of registered clusters.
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
            // Output as a JSON array
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(clusters)
            print(String(data: data, encoding: .utf8) ?? "[]")
            return
        }

        // Table-format output
        guard !clusters.isEmpty else {
            print("No clusters. Create one with: kanata create cluster <name>")
            return
        }

        // Column width calculation (max of header and data lengths)
        let nameWidth    = max(4, clusters.map(\.name).map(\.count).max() ?? 4)
        let statusWidth  = max(6, clusters.map { $0.status.rawValue.count }.max() ?? 6)
        let portWidth    = max(12, clusters.map { "\($0.kubeletPort)".count }.max() ?? 12)
        let subnetWidth  = max(6, clusters.map(\.subnet).map(\.count).max() ?? 6)
        let contextWidth = max(7, clusters.map(\.contextName).map(\.count).max() ?? 7)
        let nodesWidth   = max(5, clusters.map { "\($0.nodes.count)".count }.max() ?? 5)

        // Pad with spaces on the right to align to `width` characters. Never truncate.
        func col(_ s: String, _ w: Int) -> String {
            s.count >= w ? s : s + String(repeating: " ", count: w - s.count)
        }

        // Header
        let header = col("NAME", nameWidth) + "  " + col("STATUS", statusWidth) + "  " +
            col("KUBELET-PORT", portWidth) + "  " + col("SUBNET", subnetWidth) + "  " +
            col("NODES", nodesWidth) + "  " + col("CONTEXT", contextWidth)
        print(header)

        // Data rows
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
