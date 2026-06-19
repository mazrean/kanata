// Sources/kanata/Commands/GetClusters.swift
//
// kanata get clusters [--json]
// ADR-0021 §C-4: クラスタ一覧表示サブコマンド。
// 実装は F-7 で行う。

import ArgumentParser

/// `kanata get clusters` — 登録済みクラスタ一覧を表示する。
struct GetClusters: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clusters",
        abstract: "List kanata clusters."
    )

    @Flag(name: .long, help: "Output as JSON.")
    var json: Bool = false

    mutating func run() async throws {
        // TODO(F-7): 実装
        // ClusterRegistry.list() で全クラスタを取得し表形式または JSON で出力する。
        // 出力例:
        //   NAME        STATUS    KUBELET-PORT  SUBNET           CONTEXT
        //   dev         running   10250         192.168.100.0    kanata-dev
        throw CleanExit.message("not yet implemented (F-7)")
    }
}
