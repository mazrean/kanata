// Sources/kanata/Commands/CreateCluster.swift
//
// kanata create cluster <name> [flags]
// ADR-0021 §C-2: クラスタ作成サブコマンド。

import ArgumentParser
import ClusterManager
import ControlPlane
import Foundation
import Logging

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
        let logger = Logger(label: "kanata.create-cluster")

        // 1. バリデーション + ClusterPaths 構築
        try ClusterPaths.validate(name: name)
        let paths = try ClusterPaths(name: name)

        // 2. 重複確認
        let registry = ClusterRegistry()
        if try await registry.get(name: name) != nil {
            throw ValidationError("cluster '\(name)' already exists")
        }

        // 3. サブネット確定
        let subnet: String
        if !podSubnet.isEmpty {
            subnet = podSubnet
        } else {
            let existing = try await registry.list()
            let usedSubnets = Set(existing.map(\.subnet))
            subnet = try SubnetAllocator.allocate(usedSubnets: usedSubnets)
        }

        // 4. kubelet ポート確定
        let resolvedKubeletPort: Int
        if kubeletPort != 0 {
            resolvedKubeletPort = kubeletPort
        } else {
            let existing = try await registry.list()
            let usedPorts = Set(existing.map(\.kubeletPort))
            resolvedKubeletPort = try KubeletPortAllocator.allocate(usedPorts: usedPorts)
        }

        // 5. ClusterDescriptor 構築 + 永続化 (status: .creating)
        var descriptor = ClusterDescriptor(
            name: name,
            subnet: subnet,
            kubeletPort: resolvedKubeletPort,
            contextName: paths.contextName,
            netdServiceName: paths.netdServiceName,
            netdLabel: paths.netdLabel,
            nodeLabel: paths.nodeLabel,
            stateDir: paths.stateDir,
            createdAt: Date(),
            status: .creating
        )
        try await registry.add(descriptor)

        // 6. ディレクトリ作成 (stateDir, runDir, pkiDir, staticPodsDir, coreDNSConfigDir)
        let fm = FileManager.default
        for dir in [paths.stateDir, paths.runDir, paths.pkiDir, paths.staticPodsDir, paths.coreDNSConfigDir] {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }

        // 7. PKI 生成 — apiserverIP/etcdIP はサブネットの .2/.3
        let subnetPrefix = subnet.split(separator: ".").prefix(3).joined(separator: ".")
        let apiserverIP = "\(subnetPrefix).2"
        let etcdIP = "\(subnetPrefix).3"
        try PKIBootstrapper.ensurePKI(
            pkiDir: paths.pkiDir,
            apiserverIP: apiserverIP,
            etcdIP: etcdIP,
            logger: logger
        )

        // 8. admin.kubeconfig 生成
        try AdminKubeconfig.generate(
            pkiDir: paths.pkiDir,
            apiserverIP: apiserverIP,
            outPath: paths.adminKubeconfigPath,
            clusterName: paths.kubeClusterName,
            contextName: paths.contextName,
            userName: paths.kubeUserName,
            logger: logger
        )

        // 9. ~/.kube/config へ非破壊マージ
        let userKubeconfig = "\(NSHomeDirectory())/.kube/config"
        try KubeconfigMerger.mergeNonDestructive(
            adminKubeconfigPath: paths.adminKubeconfigPath,
            into: userKubeconfig,
            logger: logger
        )

        // 10. バイナリパス解決 + netd plist 書き出し
        let execDir = URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent().path
        let kanataBinaryPath = "\(execDir)/kanata"
        let netdBinaryPath = "\(execDir)/kanata-netd"
        let shimBinaryPath = "\(execDir)/kanata-pod-shim"

        let netdPlist = LaunchdManager.netdPlistContent(
            paths: paths,
            descriptor: descriptor,
            netdBinaryPath: netdBinaryPath,
            kernelPath: kernelPath,
            natKernelPath: natKernelPath,
            artifactsDir: artifactsDir,
            homeDir: NSHomeDirectory()
        )
        guard let netdPlistData = netdPlist.data(using: .utf8) else {
            throw ValidationError("failed to encode netd plist")
        }
        fm.createFile(atPath: paths.netdPlistPath, contents: netdPlistData)

        // 11. node plist 書き出し
        let nodePlist = LaunchdManager.nodePlistContent(
            paths: paths,
            descriptor: descriptor,
            kanataBinaryPath: kanataBinaryPath,
            shimBinaryPath: shimBinaryPath,
            kernelPath: kernelPath,
            natKernelPath: natKernelPath,
            artifactsDir: artifactsDir,
            homeDir: NSHomeDirectory()
        )
        guard let nodePlistData = nodePlist.data(using: .utf8) else {
            throw ValidationError("failed to encode node plist")
        }
        fm.createFile(atPath: paths.nodePlistPath, contents: nodePlistData)

        // 12. netd を先に bootstrap
        try LaunchdManager.bootstrapNetd(paths: paths, userID: getuid())

        // 13. node を bootstrap
        try LaunchdManager.bootstrapNode(paths: paths, userID: getuid())

        // 14. status: .running に更新
        descriptor.status = .running
        try await registry.update(descriptor)

        // 15. 成功メッセージ
        print("Cluster '\(name)' created. Try: kubectl --context kanata-\(name) get nodes")
    }
}
