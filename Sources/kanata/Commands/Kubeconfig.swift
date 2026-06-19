// Sources/kanata/Commands/Kubeconfig.swift
//
// kanata kubeconfig [<name>] [--merge]
// ADR-0021 §C-5: kubeconfig 操作サブコマンド。

import ArgumentParser
import ClusterManager
import ControlPlane
import Foundation
import Logging

/// `kanata kubeconfig [<name>]` — kubeconfig を操作する。
///
/// 引数なし: 全 kanata context を `~/.kube/config` に再マージ(冪等)。
/// 引数あり: 指定クラスタの admin.kubeconfig を stdout に出力する。
/// --merge: 指定クラスタの admin.kubeconfig を ~/.kube/config にマージする。
struct Kubeconfig: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "kubeconfig",
        abstract: "Manage kubeconfig for kanata clusters."
    )

    @Argument(help: "Cluster name (default: list all kanata contexts).")
    var name: String?

    @Flag(help: "Merge into ~/.kube/config (non-destructive).")
    var merge: Bool = false

    mutating func run() async throws {
        let logger = Logger(label: "kanata.kubeconfig")
        let userKubeconfig = "\(NSHomeDirectory())/.kube/config"

        if let clusterName = name {
            // 名前指定あり: 存在確認
            let registry = ClusterRegistry()
            guard try await registry.get(name: clusterName) != nil else {
                throw ValidationError("no such cluster: '\(clusterName)'")
            }
            let paths = try ClusterPaths(name: clusterName)

            if merge {
                // --merge: admin.kubeconfig を ~/.kube/config にマージ
                try KubeconfigMerger.mergeNonDestructive(
                    adminKubeconfigPath: paths.adminKubeconfigPath,
                    into: userKubeconfig,
                    logger: logger
                )
                print("Merged '\(clusterName)' into \(userKubeconfig)")
            } else {
                // --merge なし: admin.kubeconfig の内容を stdout に出力
                guard let content = try? String(contentsOfFile: paths.adminKubeconfigPath, encoding: .utf8) else {
                    throw ValidationError("admin.kubeconfig not found for cluster '\(clusterName)': \(paths.adminKubeconfigPath)")
                }
                print(content, terminator: "")
            }
        } else {
            // 名前指定なし: 全クラスタを ~/.kube/config に再マージ
            let registry = ClusterRegistry()
            let clusters = try await registry.list()

            guard !clusters.isEmpty else {
                print("No clusters found. Create one with: kanata create cluster <name>")
                return
            }

            for descriptor in clusters {
                let paths = try ClusterPaths(name: descriptor.name)
                guard FileManager.default.fileExists(atPath: paths.adminKubeconfigPath) else {
                    logger.warning(
                        "admin.kubeconfig が見つからないためスキップ",
                        metadata: ["cluster": "\(descriptor.name)", "path": "\(paths.adminKubeconfigPath)"]
                    )
                    continue
                }
                try KubeconfigMerger.mergeNonDestructive(
                    adminKubeconfigPath: paths.adminKubeconfigPath,
                    into: userKubeconfig,
                    logger: logger
                )
            }
            print("Merged \(clusters.count) cluster(s) into \(userKubeconfig)")
        }
    }
}
