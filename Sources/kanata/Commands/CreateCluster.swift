// Sources/kanata/Commands/CreateCluster.swift
//
// kanata create cluster <name> [flags]
// ADR-0021 §C-2: クラスタ作成サブコマンド。

import ArgumentParser
import ClusterManager
import ControlPlane
import Foundation
import KanataCore
import Logging
import SwiftkubeClient
import VmnetSupport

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

    /// コントロールプレーンの起動を待機するかどうか。
    /// --no-wait を渡すと旧来の fire-and-forget 動作になる。
    @Flag(inversion: .prefixedNo, help: "Wait for control plane to be ready before returning (default: true). Use --no-wait for fire-and-forget.")
    var wait: Bool = true

    /// コントロールプレーン待機のタイムアウト秒数。
    @Option(help: "Timeout in seconds to wait for control plane readiness (default: 300).")
    var timeout: Int = 300

    /// kanata-probe バイナリを含むディレクトリの絶対パス。省略時は brew/dev レイアウトから自動検出。
    @Option(help: "Directory containing the kanata-probe binary (default: auto-detect brew/dev layout).")
    var probeBinDir: String = ""

    /// gw-image OCI Layout ディレクトリの絶対パス。省略時は brew/dev レイアウトから自動検出。
    @Option(help: "Directory containing the gw-image OCI layout (default: auto-detect brew/dev layout).")
    var gwImageDir: String = ""

    mutating func run() async throws {
        // root ガード: gui/<uid> ドメインと ~/.kanata はログインセッションを必要とする。
        // root (uid 0) には GUI セッションがないため launchctl bootstrap gui/0 が失敗する。
        // また PKI/kubeconfig が /var/root/ に書かれてしまい通常ユーザーから参照できなくなる。
        // Makefile が sudo を剥がして呼び出す責務を持つ: `make install-dev` (sudo) → `make create-cluster` (非 sudo)。
        if getuid() == 0 {
            throw ValidationError(
                "create cluster must run as your normal user, not root. "
                + "launchd's gui/<uid> domain and ~/.kanata require your login session. "
                + "Run: `make install-dev` (with sudo) then `make create-cluster` (without sudo)."
            )
        }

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
            subnet = try SubnetAllocator.allocate(
                usedSubnets: usedSubnets,
                isAvailable: { candidate in
                    guard #available(macOS 26.0, *) else { return true }
                    return VmnetNetworkOwner.isSubnetAvailable(subnet: candidate)
                }
            )
        }

        // 4. kubelet ポート確定
        let resolvedKubeletPort: Int
        if kubeletPort != 0 {
            // 明示指定: OS レベルで既に占有されていないか確認する。
            // 旧シングルトン io.kanata.kanata が :10250 を掴んでいると
            // ここで早期に失敗し、意味のあるエラーを出せる。
            guard KubeletPortAllocator.isPortAvailable(kubeletPort) else {
                throw ValidationError(
                    "kubelet port \(kubeletPort) is already in use by another process "
                    + "(possibly a legacy `io.kanata.kanata` singleton holding :\(kubeletPort)). "
                    + "Free it (see docs/user/troubleshooting.md) or choose a different --kubelet-port."
                )
            }
            resolvedKubeletPort = kubeletPort
        } else {
            let existing = try await registry.list()
            let usedPorts = Set(existing.map(\.kubeletPort))
            // allocate は OS レベルの bind probe で実占有も回避する(porter 実装)。
            // 旧シングルトンが :10250 を掴んでいる場合も自動的にスキップされる。
            resolvedKubeletPort = try KubeletPortAllocator.allocate(usedPorts: usedPorts)
        }

        // 5. ClusterDescriptor 構築 + 永続化 (status: .creating)
        var descriptor = ClusterDescriptor(
            name: name,
            subnet: subnet,
            kubeletPort: resolvedKubeletPort,
            contextName: paths.contextName,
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

        // 7. バイナリパス解決 + カーネル/成果物パス絶対化
        // ADR-0022 (M23 Stage C): pod-host 統合により netd は廃止。
        //   - 旧フロー: netd bootstrap → XPC で実 subnet 取得 → その subnet で PKI 生成。
        //   - 新フロー: 割当 subnet (SubnetAllocator が返した descriptor.subnet) を直接 PKI に使う。
        //     run-node が in-process で同じ subnet を hint に vmnet network を 1 つ所有し、
        //     read-back 値が割当 subnet と一致することを run-node 側で検証する (silent 不整合を防ぐ)。
        // argv[0] が実在しないパスに解決される場合があるため ExecutableResolver 経由で堅牢に解決する。
        let kanataBinaryPath = try ExecutableResolver.resolveKanata(argv0: CommandLine.arguments[0])

        // artifacts-dir は OCI キャッシュ/rootfs を書き出す書込可能ディレクトリ。
        // brew インストールでは cwd に .artifacts が無く(read-only な brew prefix にも書けない)ため、
        // デフォルト値かつ cwd に .artifacts が存在しない場合は per-cluster の書込可能ディレクトリへ退避する。
        // dev(リポジトリ cwd に .artifacts が在る)は挙動不変。
        var artifactsDirInput = artifactsDir
        if artifactsDir == ".artifacts" {
            let cwdArtifacts = "\(FileManager.default.currentDirectoryPath)/.artifacts"
            if !fm.fileExists(atPath: cwdArtifacts) {
                artifactsDirInput = "\(paths.stateDir)/artifacts"
                try fm.createDirectory(atPath: artifactsDirInput, withIntermediateDirectories: true)
            }
        }

        // kernel/nat-kernel/artifacts-dir のデフォルトが相対パスのため、
        // kanata 起動時の cwd 基準で絶対化する(plist の WorkingDirectory はクラスタ状態ディレクトリなので
        // そこ基準で解決すると存在しないパスになる)。kernel/nat-kernel は cwd で見つからなければ
        // brew レイアウト(<binDir>/../share/kanata/...)へフォールバックする。
        // 解決失敗時はここで throw され bootstrap に入らない。
        let resolvedArtifacts = try ArtifactPaths.resolve(
            kernelPath: kernelPath,
            natKernelPath: natKernelPath,
            artifactsDir: artifactsDirInput,
            baseDir: FileManager.default.currentDirectoryPath,
            kanataBinaryPath: kanataBinaryPath
        )

        // probe バイナリディレクトリを解決する。probe が存在しない場合はここで fail-fast する。
        let resolvedProbeDir = try ProbePathResolver.resolve(
            explicit: probeBinDir,
            kanataBinaryPath: kanataBinaryPath,
            baseDir: FileManager.default.currentDirectoryPath
        )

        // gw-image OCI Layout を解決する。見つからなくても gateway はレジストリ pull に
        // フォールバックできるため fail-fast せず空文字列を渡す(run-node 側で再解決される)。
        let resolvedGwImageDir = (try? GwImagePathResolver.resolve(
            explicit: gwImageDir,
            kanataBinaryPath: kanataBinaryPath,
            baseDir: FileManager.default.currentDirectoryPath
        )) ?? ""

        // 8. node plist 書き出し (ADR-0022: netd plist は廃止、node 1 ジョブのみ)
        let nodePlist = LaunchdManager.nodePlistContent(
            paths: paths,
            descriptor: descriptor,
            kanataBinaryPath: kanataBinaryPath,
            probeBinDir: resolvedProbeDir,
            kernelPath: resolvedArtifacts.kernelPath,
            natKernelPath: resolvedArtifacts.natKernelPath,
            artifactsDir: resolvedArtifacts.artifactsDir,
            gwImageDir: resolvedGwImageDir,
            homeDir: NSHomeDirectory()
        )
        guard let nodePlistData = nodePlist.data(using: .utf8) else {
            throw ValidationError("failed to encode node plist")
        }
        fm.createFile(atPath: paths.nodePlistPath, contents: nodePlistData)

        // 9-10. (ADR-0022 で削除) netd bootstrap + XPC subnet fetch は廃止。
        // pod-host 統合により run-node が in-process で vmnet network を所有するため、
        // ここで先に PKI/kubeconfig を生成 → run-node bootstrap → run-node が同じ subnet で
        // network 作成 → 生成済み PKI で CP 起動、の順を保つ。
        // PKI に使う subnet は割当値 (descriptor.subnet) を直接使う。
        // run-node 起動後の read-back 検証で割当 subnet と実 subnet の一致を保証する (KanataCommand)。

        // 11. PKI 生成 — apiserverIP/etcdIP は割当サブネットの .2/.3
        let assignedSubnetPrefix = descriptor.subnet.split(separator: ".").prefix(3).joined(separator: ".")
        let apiserverIP = "\(assignedSubnetPrefix).2"
        let etcdIP = "\(assignedSubnetPrefix).3"
        try PKIBootstrapper.ensurePKI(
            pkiDir: paths.pkiDir,
            apiserverIP: apiserverIP,
            etcdIP: etcdIP,
            logger: logger
        )

        // 12. admin.kubeconfig 生成(server は 127.0.0.1 固定: AdminKubeconfig.swift で解決)
        try AdminKubeconfig.generate(
            pkiDir: paths.pkiDir,
            outPath: paths.adminKubeconfigPath,
            clusterName: paths.kubeClusterName,
            contextName: paths.contextName,
            userName: paths.kubeUserName,
            logger: logger
        )

        // 12b. controller-manager.conf / scheduler.conf 生成(server は apiserverIP 実 IP)
        // cm/scheduler は VM 内で直接 apiserver に繋ぐため 127.0.0.1 ではなく実 IP を使う。
        try AdminKubeconfig.generateComponentKubeconfig(
            pkiDir: paths.pkiDir,
            apiserverIP: apiserverIP,
            outPath: (paths.pkiDir as NSString).appendingPathComponent("controller-manager.conf"),
            clusterName: paths.kubeClusterName,
            contextName: "system:kube-controller-manager",
            userName: "system:kube-controller-manager",
            certName: "controller-manager",
            logger: logger
        )
        try AdminKubeconfig.generateComponentKubeconfig(
            pkiDir: paths.pkiDir,
            apiserverIP: apiserverIP,
            outPath: (paths.pkiDir as NSString).appendingPathComponent("scheduler.conf"),
            clusterName: paths.kubeClusterName,
            contextName: "system:kube-scheduler",
            userName: "system:kube-scheduler",
            certName: "scheduler",
            logger: logger
        )

        // 13. ~/.kube/config へ非破壊マージ
        let userKubeconfig = "\(NSHomeDirectory())/.kube/config"
        try KubeconfigMerger.mergeNonDestructive(
            adminKubeconfigPath: paths.adminKubeconfigPath,
            into: userKubeconfig,
            logger: logger
        )

        // 14. (ADR-0022 で削除) descriptor.subnet は割当値のまま。
        // run-node の read-back 検証が実 subnet と割当 subnet の一致を保証するため、
        // ここでの subnet 上書きは不要 (XPC fetch を廃止したことに伴う)。

        // 15. node を bootstrap (in-process pod-host。netd ジョブは存在しない)
        try LaunchdManager.bootstrapNode(paths: paths, userID: getuid())

        // 16. コントロールプレーン待機 (--no-wait なら従来の fire-and-forget)
        if wait {
            let exitCode = await waitForControlPlane(
                adminKubeconfigPath: paths.adminKubeconfigPath,
                nodeName: nodeName,
                clusterName: name,
                timeoutSeconds: timeout,
                nodeLabel: paths.nodeLabel,
                userID: getuid(),
                kubeletPort: resolvedKubeletPort,
                logger: logger
            )
            if exitCode != 0 {
                // status は .creating のまま残す (registry.update は呼ばない)
                throw ExitCode(exitCode)
            }
        }

        // 17. status: .running に更新
        descriptor.status = .running
        try await registry.update(descriptor)

        // 18. 成功メッセージ
        print("Cluster '\(name)' created. Try: kubectl --context kanata-\(name) get nodes")
    }
}

// MARK: - コントロールプレーン待機ヘルパー

/// crash-loop 監視の結果を表す内部型。
private enum CrashLoopResult: Sendable {
    /// 正常: crash-loop は検出されなかった(タイムアウトか Task キャンセルで終了)。
    case notDetected
    /// crash-loop 検出。最後に観測した終了コードを保持する。
    case detected(lastExitCode: Int)
}

/// admin.kubeconfig でクライアントを生成し ControlPlaneReadiness を実行する。
/// 成功なら 0、タイムアウト/失敗なら 1 を返す。
///
/// crash-loop 検出時は ControlPlaneReadiness の待機を早期キャンセルし、
/// 明確なエラーメッセージを出力して 1 を返す。
///
/// - Parameters:
///   - adminKubeconfigPath: admin kubeconfig のパス。
///   - nodeName: コントロールプレーン VM のノード名。
///   - clusterName: クラスタ名(エラーメッセージ用)。
///   - timeoutSeconds: 全体待機タイムアウト秒数。
///   - nodeLabel: ノードの launchd ジョブラベル(例: `io.kanata.kanata.dev`)。
///   - userID: 現在のユーザー UID。launchctl query に使用。
///   - kubeletPort: 確定済み kubelet ポート(エラーメッセージ用)。
///   - logger: ロガー。
private func waitForControlPlane(
    adminKubeconfigPath: String,
    nodeName: String,
    clusterName: String,
    timeoutSeconds: Int,
    nodeLabel: String,
    userID: uid_t,
    kubeletPort: Int,
    logger: Logger
) async -> Int32 {
    // admin.kubeconfig から RawRestClient を構築する。
    // SwiftkubeClient の KubeConfig ローダーで TLS/認証を解決する。
    let rawClient: any RawRestClient
    do {
        let kubeConfig = try KubeConfig.from(url: URL(fileURLWithPath: adminKubeconfigPath))
        guard let kubeClient = KubernetesClient(kubeConfig: kubeConfig, contextName: nil) else {
            logger.error("waitForControlPlane: KubernetesClient init failed")
            print("Error: could not load admin kubeconfig — check \(adminKubeconfigPath)")
            return 1
        }
        rawClient = try KubernetesRawRestClient(
            config: kubeClient.config,
            logger: Logger(label: "kanata.cp-wait")
        )
        // kubeClient は shutdown 不要: KubernetesRawRestClient が独自の HTTPClient を持つ。
        try? kubeClient.syncShutdown()
    } catch {
        logger.error("waitForControlPlane: failed to build client", metadata: ["error": .string("\(error)")])
        print("Error: failed to load admin kubeconfig: \(error)")
        return 1
    }

    let waiter = ControlPlaneReadiness(
        client: rawClient,
        nodeName: nodeName,
        timeout: .seconds(timeoutSeconds),
        logger: Logger(label: "kanata.cp-readiness")
    )

    print("Waiting for control plane (timeout: \(timeoutSeconds)s)...")

    // ControlPlaneReadiness.wait と crash-loop 監視を並走させる。
    // ControlPlaneReadiness は Task.isCancelled を見るため、
    // 監視タスクが crash-loop を検出したら Task をキャンセルして早期脱出できる。
    let (result, crashLoopResult) = await withTaskGroup(
        of: (ReadinessResult?, CrashLoopResult?).self
    ) { group in

        // タスク 1: ControlPlaneReadiness.wait
        group.addTask {
            let r = await waiter.wait { progress in
                switch progress {
                case .apiserverWaiting(let attempt):
                    // 5 回に 1 回だけ表示する(出力が多くなりすぎないよう)
                    if attempt == 1 || attempt % 5 == 0 {
                        print("  Waiting for apiserver... (attempt \(attempt))")
                    }
                case .apiserverReady:
                    print("  ✓ apiserver /readyz ok")
                case .componentReady(let component):
                    print("  ✓ \(component)")
                case .progress(let ready, let total):
                    _ = (ready, total) // 現在は componentReady で個別表示しているため省略
                }
            }
            return (r, nil)
        }

        // タスク 2: crash-loop 監視
        // 連続して hasFailed を観測した回数が閾値に達したら crash-loop とみなす。
        // 起動直後は pid がまだ立っていない/初回クラッシュまでのラグがあるため、
        // 最低 3 秒の初期猶予を設けてからポーリングを開始する。
        group.addTask {
            let crashLoopThreshold = 3       // 連続 hasFailed 回数でcrash-loop判定
            let pollIntervalNs: UInt64 = 3_000_000_000  // 3 秒ごとに問い合わせ
            let initialDelayNs: UInt64 = 3_000_000_000  // 起動直後の猶予 3 秒

            // 初期猶予: launchd が ジョブを立ち上げるのを待つ
            try? await Task.sleep(nanoseconds: initialDelayNs)

            var consecutiveFailures = 0
            var lastObservedExitCode: Int = 0

            while !Task.isCancelled {
                if let status = LaunchdJobStatus.query(label: nodeLabel, userID: userID) {
                    if status.hasFailed {
                        consecutiveFailures += 1
                        lastObservedExitCode = status.lastExitCode ?? 0
                        logger.debug(
                            "waitForControlPlane: node job hasFailed",
                            metadata: [
                                "consecutiveFailures": .string("\(consecutiveFailures)"),
                                "lastExitCode": .string("\(lastObservedExitCode)"),
                            ]
                        )
                        if consecutiveFailures >= crashLoopThreshold {
                            // crash-loop 確定 → 対応する ReadinessResult が不要なので nil
                            return (nil, .detected(lastExitCode: lastObservedExitCode))
                        }
                    } else {
                        // 起動中 or 正常稼働 → カウンタリセット
                        consecutiveFailures = 0
                    }
                }
                // ジョブが未登録(nil)の場合は「まだ登録中」として待機を継続する

                try? await Task.sleep(nanoseconds: pollIntervalNs)
            }
            return (nil, .notDetected)
        }

        // どちらかのタスクが先に結果を返したらもう一方をキャンセルして終了する。
        var readinessResult: ReadinessResult? = nil
        var crashResult: CrashLoopResult = .notDetected

        // 最初に完了したタスクを受け取る
        if let first = await group.next() {
            if let r = first.0 {
                // ControlPlaneReadiness が先に完了 → 監視タスクをキャンセル
                readinessResult = r
                group.cancelAll()
            } else if let c = first.1 {
                // 監視タスクが先に結果を返した
                crashResult = c
                group.cancelAll()
                // ControlPlaneReadiness タスクの後処理を待つ(リソース解放)
                _ = await group.next()
            }
        }

        // crash-loop が検出された場合は ReadinessResult は nil のまま
        return (readinessResult, crashResult)
    }

    // crash-loop 検出: 明確なエラーを表示して早期終了
    if case .detected(let exitCode) = crashLoopResult {
        print("Error: node process is crash-looping (last exit code = \(exitCode)) — control plane cannot start.")
        print("  This usually means the kubelet port :\(kubeletPort) is already in use (e.g. a legacy `io.kanata.kanata` singleton).")
        print("  See: docs/user/troubleshooting.md")
        print("  Logs: /tmp/kanata-\(clusterName).log")
        print("  Cluster '\(clusterName)' left in 'creating' state for inspection.")
        return 1
    }

    guard let result else {
        // ControlPlaneReadiness の結果が nil になることは通常ないが念のため
        print("Error: control plane wait was interrupted unexpectedly.")
        return 1
    }

    if result.success {
        return 0
    }

    // タイムアウト/失敗: 詳細を表示して非ゼロ終了
    let readyNames    = result.components.filter(\.isReady).map(\.component.rawValue)
    let notReadyNames = result.notReady.map(\.rawValue)

    print("Error: control plane did not become ready within \(timeoutSeconds)s.")
    if !readyNames.isEmpty {
        print("  Ready:     \(readyNames.joined(separator: ", "))")
    }
    print("  Not ready: \(notReadyNames.joined(separator: ", "))")
    print("  Logs: /tmp/kanata-\(clusterName).log")
    print("  Cluster '\(clusterName)' left in 'creating' state for inspection.")
    return 1
}
