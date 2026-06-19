// Sources/kanata/Commands/DeleteCluster.swift
//
// kanata delete cluster <name> [--force]
// ADR-0021 §C-3: クラスタ削除サブコマンド。
// 実装は F-7 で行う。

import ArgumentParser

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
        // TODO(F-7): 実装
        // 1. ClusterRegistry.get(name:) で存在確認
        // 2. --force でなければ確認プロンプト
        // 3. ClusterRegistry.update(...) status: .deleting
        // 4. LaunchdManager.bootoutNode(...)
        // 5. LaunchdManager.bootoutNetd(...)
        // 6. KubeconfigMerger.removeCluster(...) で ~/.kube/config からエントリ削除
        // 7. FileManager.removeItem(stateDir)
        // 8. ClusterRegistry.remove(name:)
        throw CleanExit.message("not yet implemented (F-7)")
    }
}
