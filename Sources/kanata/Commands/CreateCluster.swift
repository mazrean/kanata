// Sources/kanata/Commands/CreateCluster.swift
//
// kanata create cluster <name> [flags]
// ADR-0021 §C-2: クラスタ作成サブコマンド。
// 実装は F-7 で行う。

import ArgumentParser
import Foundation

/// `kanata create cluster <name>` — 新規クラスタを作成し launchd に登録する。
struct CreateCluster: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cluster",
        abstract: "Create a new kanata cluster."
    )

    @Argument(help: "Cluster name ([a-z0-9-], max 63 chars).")
    var name: String

    /// Pod サブネット。省略時は SubnetAllocator が 192.168.100.0〜199.0 から自動割当。
    @Option(help: "Pod subnet base (default: auto-allocate from 192.168.100.0/24 range).")
    var podSubnet: String = ""

    /// kubelet ポート。省略時は 10250〜10349 から最小空きポートを自動割当。
    @Option(help: "kubelet port (default: auto-allocate from 10250+).")
    var kubeletPort: Int = 0

    @Option(help: "Path to the Linux kernel image.")
    var kernelPath: String = ".artifacts/kernel/vmlinux"

    @Option(help: "Path to the NAT-enabled kernel image for the gateway VM.")
    var natKernelPath: String = ".artifacts/nat-kernel/vmlinux"

    @Option(help: "Directory for OCI image cache and rootfs images.")
    var artifactsDir: String = ".artifacts"

    @Option(help: "Node name (default: hostname).")
    var nodeName: String = ProcessInfo.processInfo.hostName

    mutating func run() async throws {
        // TODO(F-7): 実装
        // 1. ClusterPaths.validate(name:) でバリデーション
        // 2. ClusterRegistry.get(name:) で重複確認
        // 3. SubnetAllocator / kubelet port allocator で確定
        // 4. ClusterDescriptor 構築 + ClusterRegistry.add(_:) (status: .creating)
        // 5. stateDir 以下を mkpath
        // 6. PKIBootstrapper.ensurePKI(...)
        // 7. AdminKubeconfig.generate(...)
        // 8. KubeconfigMerger.mergeNonDestructive(...)
        // 9. LaunchdManager: netd plist 書き出し + bootstrapNetd
        // 10. LaunchdManager: node plist 書き出し + bootstrapNode
        // 11. ClusterRegistry.update(...) status: .running
        // 12. 成功メッセージ出力
        throw CleanExit.message("not yet implemented (F-7)")
    }
}
