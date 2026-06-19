// Sources/kanata/Commands/Kubeconfig.swift
//
// kanata kubeconfig [<name>] [--merge]
// ADR-0021 §C-5: kubeconfig 操作サブコマンド。
// 実装は F-7 で行う。

import ArgumentParser

/// `kanata kubeconfig [<name>]` — kubeconfig を操作する。
///
/// 引数なし: 全 kanata context を `~/.kube/config` に再マージ(冪等)。
/// 引数あり: 指定クラスタの admin.kubeconfig を stdout に出力する。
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
        // TODO(F-7): 実装
        // name が nil の場合: ClusterRegistry.list() で全クラスタを走査し
        //   KubeconfigMerger.mergeNonDestructive(...) で ~/.kube/config に再マージ。
        // name が指定の場合: ClusterPaths(name:).adminKubeconfigPath の内容を stdout に出力。
        // --merge フラグ: 指定クラスタの admin.kubeconfig を ~/.kube/config にマージ。
        throw CleanExit.message("not yet implemented (F-7)")
    }
}
