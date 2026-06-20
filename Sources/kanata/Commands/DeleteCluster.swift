// Sources/kanata/Commands/DeleteCluster.swift
//
// kanata delete cluster <name> [--force]
// ADR-0021 §C-3: クラスタ削除サブコマンド。

import ArgumentParser
import ClusterManager
import ControlPlane
import Foundation
import Logging

/// `kanata delete cluster <name>` — クラスタを停止し状態ディレクトリを削除する。
struct DeleteCluster: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cluster",
        abstract: "Delete a kanata cluster."
    )

    @Argument(help: "Cluster name to delete.")
    var name: String

    @Flag(help: "Skip confirmation prompt.")
    var force: Bool = false

    mutating func run() async throws {
        // root ガード: bootout も gui/<uid> ドメインを使うため root では失敗する。
        // また ~/.kube/config の更新が /var/root/ に当たり通常ユーザーに影響しない。
        // root で誤作成した残留物 (/var/root/.kanata) は手動で sudo rm -rf /var/root/.kanata で削除すること。
        if getuid() == 0 {
            throw ValidationError(
                "delete cluster must run as your normal user, not root. "
                + "launchd's gui/<uid> domain requires your login session. "
                + "Run: `make delete-cluster` (without sudo)."
            )
        }

        let logger = Logger(label: "kanata.delete-cluster")

        // 1. 存在確認
        let registry = ClusterRegistry()
        guard var descriptor = try await registry.get(name: name) else {
            throw ValidationError("no such cluster: '\(name)'")
        }

        // 2. 確認プロンプト (--force でなければ)
        if !force {
            print("Delete cluster '\(name)'? [y/N] ", terminator: "")
            let answer = readLine() ?? ""
            guard answer == "y" || answer == "Y" else {
                print("Aborted.")
                return
            }
        }

        let paths = try ClusterPaths(name: name)

        // 3. status: .deleting に更新
        descriptor.status = .deleting
        try await registry.update(descriptor)

        // 4. node を停止 (ADR-0022: netd は廃止済み、node 1 ジョブのみ)。
        // node (run-node) が SIGTERM で全 pod VM を stop → クラスタ所有 vmnet network を解放する。
        // 旧 netd bootout は不要 (network 所有が run-node に統合されたため)。
        try LaunchdManager.bootoutNode(paths: paths, userID: getuid())

        // 5. ~/.kube/config から kanata-<name> エントリを削除
        let userKubeconfig = "\(NSHomeDirectory())/.kube/config"
        try KubeconfigMerger.removeCluster(
            contextName: paths.contextName,
            clusterName: paths.kubeClusterName,
            userName: paths.kubeUserName,
            from: userKubeconfig,
            logger: logger
        )

        // 6. 状態ディレクトリ全削除
        try FileManager.default.removeItem(atPath: paths.stateDir)

        // 7. レジストリから削除
        // cluster.json はディレクトリごと消えているため notFound になる可能性がある。
        // それは正常(stateDir 削除後なので)。エラーは無視する。
        try? await registry.remove(name: name)

        // 8. 完了メッセージ
        print("Cluster '\(name)' deleted.")
    }
}
