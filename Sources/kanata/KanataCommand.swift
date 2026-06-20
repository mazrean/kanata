import ArgumentParser
import ClusterManager
import ControlPlane
import Foundation
import GatewayVM
import KanataCore
import KubeletServer
import Logging
import NetdXPC
import NodeController
import PodController
import PodRuntime
import StaticPodSource
import SwiftkubeClient
import SwiftkubeModel

// MARK: - KubernetesClient adapter for MirrorPodClient

/// KubernetesClient を MirrorPodClient として使えるようにする adapter。
/// static pod mirror pod の POST/DELETE に使う。
extension KubernetesClient: MirrorPodClient {
    public func createPod(namespace: String, _ pod: core.v1.Pod) async throws -> core.v1.Pod {
        try await namespaceScoped(for: core.v1.Pod.self).create(inNamespace: .namespace(namespace), pod)
    }

    public func deletePod(namespace: String, name: String) async throws {
        do {
            try await namespaceScoped(for: core.v1.Pod.self).delete(
                inNamespace: .namespace(namespace),
                name: name,
                options: meta.v1.DeleteOptions(gracePeriodSeconds: 0)
            )
        } catch let error as SwiftkubeClientError {
            // 404 は無視 (mirror pod が既に削除済みの場合)
            if case .statusError(let status) = error, status.code == 404 { return }
            throw error
        }
    }
}

// MARK: - Root command group

@main
struct Kanata: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "kanata",
        abstract: "macOS Kubernetes node agent — runs Pods as lightweight Linux VMs.",
        version: KanataVersion.current,
        subcommands: [
            Create.self,
            Delete.self,
            Get.self,
            Kubeconfig.self,
            RunNode.self,
        ]
    )
}

// MARK: - Intermediate command groups (ADR §C-1)

struct Create: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "create",
        abstract: "Create kanata resources.",
        subcommands: [CreateCluster.self]
    )
}

struct Delete: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "delete",
        abstract: "Delete kanata resources.",
        subcommands: [DeleteCluster.self]
    )
}

struct Get: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "get",
        abstract: "Display kanata resources.",
        subcommands: [GetClusters.self]
    )
}

// MARK: - RunNode (internal subcommand; plist invokes `kanata run-node --cluster <name>`)

struct RunNode: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run-node",
        abstract: "Run the kanata node agent (internal — invoked by launchd).",
        // 内部コマンドであることを明示; `kanata --help` に表示させない (ADR §C-6)
        shouldDisplay: false
    )

    // self-host 判定のセンチネル定数: `--kubeconfig` のデフォルト値を一箇所で定義する。
    // self-host 判定は `kubeconfig == RunNode.defaultKubeconfigPath` で実値比較するため、
    // このデフォルト値が変わるならば判定ロジックも連動して変わる。
    static let defaultKubeconfigPath: String = "\(NSHomeDirectory())/.kube/config"

    // self-host モードで kanata 自身が使う admin kubeconfig のパス (legacy: --cluster 未指定時のみ)。
    // PKIBootstrapper が生成した PKI を使い AdminKubeconfig.generate() が書き出す先。
    static let adminKubeconfigPath: String =
        "\(FileManager.default.homeDirectoryForCurrentUser.path)/.kanata/admin.kubeconfig"

    // MARK: - Cluster-aware flag (ADR §C-6, §G-1)

    /// per-cluster 名。空のとき外部クラスタ参加モード (M1〜M20 互換経路)。
    @Option(help: "Cluster name (required when launched by launchd).")
    var cluster: String = ""

    // MARK: - Existing flags (すべて既存フラグを維持; 後方互換)

    @Option(help: "Path to the Linux kernel image.")
    var kernelPath: String = ".artifacts/kernel/vmlinux"

    @Option(help: "Node name to register with the cluster.")
    var nodeName: String = ProcessInfo.processInfo.hostName

    @Option(help: "Path to kubeconfig file.")
    var kubeconfig: String = RunNode.defaultKubeconfigPath

    @Option(help: "kubelet HTTPS port.")
    var kubeletPort: Int = 10250

    @Option(help: "Kubernetes context name (empty = current context).")
    var kubeContext: String = ""

    @Option(help: "Path to kanata-pod-shim binary (default: same dir as kanata).")
    var shimBinary: String = ""

    @Option(help: "Directory for OCI image cache and rootfs images.")
    var artifactsDir: String = ".artifacts"

    @Option(help: "Directory containing the kanata-probe binary (default: auto-detect brew/dev layout).")
    var probeBinDir: String = ""

    // デフォルトは ~/.kanata/run (非 root で書ける)。M8 launchd 化後は /var/run/kanata に変更。
    @Option(help: "Run directory for shim sockets and PID files (default: ~/.kanata/run).")
    var runDir: String = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.kanata/run"

    @Option(help: "vmnet subnet base address for Pod IPs (e.g. 192.168.200.0).")
    var podSubnet: String = "192.168.200.0"

    @Option(help: "Launchd Mach service name for kanata-netd.")
    var netdService: String = "io.kanata.netd"

    // M23 Stage B: pod-host mode。
    //   off (デフォルト) = 従来の shim spawn + netd 経路 (後方互換)。
    //   on               = in-process pod-host (run-node が vmnet network を 1 つ所有し
    //                      全 pod VM をプロセス内で起動。予約 1/クラスタ)。Stage C で既定化予定。
    @Option(help: "Pod host mode: off (default, shim spawn + netd) or on (in-process pod-host, vmnet reservation 1/cluster).")
    var podHostMode: String = "off"

    @Option(help: "Path to the NAT-enabled kernel image for the gateway VM (default: .artifacts/nat-kernel/vmlinux).")
    var natKernelPath: String = ".artifacts/nat-kernel/vmlinux"

    /// 認可モード。
    ///   none    = 全エンドポイント無認証(デフォルト・回帰防止)
    ///   enforce = Bearer token を Kubernetes TokenReview API で検証する(m9 互換)
    ///   rbac    = enforce + SubjectAccessReview で 403 も返す
    @Option(help: "Authentication mode: none (default), enforce (TokenReview), or rbac (TokenReview + SubjectAccessReview).")
    var authMode: String = "none"

    /// CSR モード。
    ///   off = 自己署名証明書を使う(デフォルト・回帰防止)
    ///   on  = Kubernetes kubelet-serving CSR を使って CA 署名証明書を取得する
    @Option(help: "CSR mode: off (default, self-signed) or on (kubelet-serving CSR).")
    var csrMode: String = "off"

    /// Bootstrap モード。
    ///   off = admin kubeconfig を使う(デフォルト・回帰防止)
    ///   on  = bootstrap token で client CSR を提出し node client cert を取得して
    ///         以降の全 apiserver アクセスを system:node:<nodeName> identity で行う
    @Option(help: "Bootstrap mode: off (default, admin kubeconfig) or on (client CSR bootstrap for node identity).")
    var bootstrapMode: String = "off"

    /// Bootstrap token(bootstrap-mode=on のとき必須)。
    /// `kubeadm token create --ttl=0` で発行した <id>.<secret> 形式の文字列。
    @Option(help: "Bootstrap token for client CSR (required when bootstrap-mode=on).")
    var bootstrapToken: String = ""

    /// static pod manifest ディレクトリ。指定しない場合は static pod 機能を無効にする。
    /// CP bootstrap スクリプトが生成した manifest をここに置く。
    @Option(help: "Directory to watch for static pod manifests (disabled if not set).")
    var staticPodPath: String = ""

    /// 埋め込み CP static pod を自動展開するかどうか。
    ///   on  (デフォルト) = 埋め込みテンプレートを --cp-manifest-dir に展開して読む。
    ///   off             = 埋め込み展開を行わない (--static-pod-path が別途指定されている場合も同様)。
    @Option(help: "Control plane embedded manifest mode: on (default, materialize embedded CP manifests) or off.")
    var controlPlane: String = "on"

    /// 埋め込み CP manifest を展開するディレクトリ (controlPlane=on 時のみ使用)。
    @Option(help: "Directory where embedded CP manifests are materialized (default: ~/.kanata/static-pods).")
    var cpManifestDir: String = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.kanata/static-pods"

    /// CP コンポーネントが参照する PKI ディレクトリ (証明書・kubeconfig)。
    @Option(help: "PKI directory for CP components (certs/kubeconfig, default: ~/.kanata/pki).")
    var cpPkiDir: String = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.kanata/pki"

    /// kube-apiserver の Pod IP。空の場合は podSubnet の .2 を使う。
    @Option(help: "kube-apiserver Pod IP (default: podSubnet .2, e.g. 192.168.200.2).")
    var cpApiserverIP: String = ""

    /// etcd の Pod IP。空の場合は podSubnet の .3 を使う。
    @Option(help: "etcd Pod IP (default: podSubnet .3, e.g. 192.168.200.3).")
    var cpEtcdIP: String = ""

    /// 埋め込む kube-apiserver/controller-manager/scheduler のイメージバージョン。
    @Option(help: "Kubernetes version tag for CP component images (default: v1.36.0).")
    var cpK8sVersion: String = "v1.36.0"

    /// 埋め込む etcd のイメージバージョン。
    @Option(help: "etcd image version for CP (default: 3.5.16-0).")
    var cpEtcdVersion: String = "3.5.16-0"

    /// CoreDNS Pod の固定 IP。空の場合は podSubnet の .4 を使う。
    @Option(help: "CoreDNS Pod IP (default: podSubnet .4, e.g. 192.168.200.4).")
    var cpDnsIP: String = ""

    /// CoreDNS 設定ファイルのホスト側ディレクトリ。
    @Option(help: "Host directory for CoreDNS config files (Corefile, cluster.hosts). Default: <runDir>/coredns.")
    var cpDnsConfigDir: String = ""

    /// 埋め込む CoreDNS のイメージバージョン。
    @Option(help: "CoreDNS image version for CP (default: 1.12.1).")
    var cpCoreDNSVersion: String = "1.12.1"

    // MARK: - デフォルト値のセンチネル — cluster-driven overriding 判定用

    // 各フラグのデフォルト値を定数として保持し、ユーザーが明示指定した場合 (≠ デフォルト) は
    // ClusterDescriptor の値より CLI フラグを優先する (ADR §G-1 後方互換)。
    private static let defaultRunDir: String =
        "\(FileManager.default.homeDirectoryForCurrentUser.path)/.kanata/run"
    private static let defaultCpPkiDir: String =
        "\(FileManager.default.homeDirectoryForCurrentUser.path)/.kanata/pki"
    private static let defaultCpManifestDir: String =
        "\(FileManager.default.homeDirectoryForCurrentUser.path)/.kanata/static-pods"
    private static let defaultCpDnsConfigDir: String = ""
    private static let defaultNetdService: String = "io.kanata.netd"
    private static let defaultPodSubnet: String = "192.168.200.0"
    private static let defaultKubeletPort: Int = 10250

    mutating func run() async throws {
        // MARK: - Cluster-driven overriding (ADR §C-6, §G-1, §G-4)
        //
        // --cluster が指定されている場合:
        //   ClusterPaths + ClusterDescriptor をロードし、各フラグのデフォルト値を上書きする。
        //   ユーザーが明示的に渡したフラグ (≠ デフォルト値) はそのまま維持し、後方互換を保つ。
        //
        // --cluster が空の場合:
        //   外部クラスタ参加モード。今日の Kanata.run() と完全同一の経路を維持する (ADR §G-1)。

        // per-cluster PKI/kubeconfig 生成で使うパス (cluster 指定時に差し替える)。
        // legacy self-host 経路では RunNode.adminKubeconfigPath / "kanata"/"kanata"/"kanata-admin" を使う。
        var effectiveAdminKubeconfigPath = RunNode.adminKubeconfigPath
        var effectiveContextName = "kanata"
        var effectiveKubeClusterName = "kanata"
        var effectiveKubeUserName = "kanata-admin"
        // cluster 指定時は常に self-host モード (ADR §G-4)。
        var clusterDrivenSelfHost = false

        if !cluster.isEmpty {
            // ClusterPaths バリデーション + パス導出
            let paths = try ClusterPaths(name: cluster)
            // ClusterDescriptor をロード (存在しなければ明確なエラー)
            guard let desc = try await ClusterRegistry().get(name: cluster) else {
                throw ValidationError(
                    "cluster '\(cluster)' not found — run `kanata create cluster \(cluster)` first"
                )
            }

            // デフォルト値のままであれば per-cluster 値で上書きする (明示指定は維持)
            if runDir == RunNode.defaultRunDir { runDir = paths.runDir }
            if cpPkiDir == RunNode.defaultCpPkiDir { cpPkiDir = paths.pkiDir }
            if cpManifestDir == RunNode.defaultCpManifestDir { cpManifestDir = paths.staticPodsDir }
            if cpDnsConfigDir == RunNode.defaultCpDnsConfigDir { cpDnsConfigDir = paths.coreDNSConfigDir }
            if netdService == RunNode.defaultNetdService { netdService = paths.netdServiceName }
            if podSubnet == RunNode.defaultPodSubnet { podSubnet = desc.subnet }
            if kubeletPort == RunNode.defaultKubeletPort { kubeletPort = desc.kubeletPort }

            // per-cluster admin kubeconfig / kubeconfig 名前 (ADR §E-2)
            effectiveAdminKubeconfigPath = paths.adminKubeconfigPath
            effectiveContextName = paths.contextName
            effectiveKubeClusterName = paths.kubeClusterName
            effectiveKubeUserName = paths.kubeUserName

            // cluster 指定時は常に self-host モード (ADR §G-4)
            clusterDrivenSelfHost = true
        }

        // launchd / 手動 / e2e 全経路で run-dir を保証する(e2e スクリプトの mkdir に頼らない)。
        try? FileManager.default.createDirectory(atPath: runDir, withIntermediateDirectories: true)

        bootstrapLogging()
        let logger = Logger(label: "kanata")
        logger.info("kanata \(KanataVersion.current) starting", metadata: ["node": .string(nodeName)])

        // M20 self-host 判定 (ADR §G-4):
        //   cluster 指定あり → 常に self-host モード。
        //   cluster 指定なし → controlPlane == "on" かつ --kubeconfig がデフォルト(センチネル定数)のまま
        //                   → self-host モード。PKI/admin kubeconfig を自動生成し kanata 自身もそれを使う。
        //                   → それ以外(--kubeconfig 明示, controlPlane=off)
        //                   → 外部クラスタ参加モード。生成は一切行わず M1〜M19 互換経路を維持する。
        //   e2e は --kubeconfig を明示渡しするため必ず外部クラスタ参加モードに落ちる(回帰防止)。
        let isSelfHostMode =
            clusterDrivenSelfHost || (controlPlane == "on" && kubeconfig == RunNode.defaultKubeconfigPath)

        // M20 self-host 時は KubeConfig.from(...) より前に PKI/kubeconfig を生成し、
        // kanata 自身が読む kubeconfig パスを admin.kubeconfig に差し替える。
        // --kubeconfig 明示指定の場合はこのブロックをスキップする(回帰防止)。
        let effectiveKubeconfigPath: String
        if isSelfHostMode {
            // apiserverIP / etcdIP の導出 (CP materialize ブロックと同一ロジック、重複なく共有)。
            // podSubnet は netd 整合前だが PKI/kubeconfig 生成は IP のみ必要なので問題ない。
            // cpApiserverIP/cpEtcdIP が明示されていればそれを優先する(既存挙動を維持)。
            let subnetParts = podSubnet.components(separatedBy: ".")
            let subnetPrefix = subnetParts.count == 4
                ? "\(subnetParts[0]).\(subnetParts[1]).\(subnetParts[2])"
                : "192.168.200"
            let apiserverIP = cpApiserverIP.isEmpty ? "\(subnetPrefix).2" : cpApiserverIP
            let etcdIP = cpEtcdIP.isEmpty ? "\(subnetPrefix).3" : cpEtcdIP

            logger.info(
                "kanata: self-host モード — PKI/kubeconfig を自動生成します",
                metadata: ["apiserverIP": .string(apiserverIP), "etcdIP": .string(etcdIP)]
            )

            // PKI 生成は致命的失敗 → logger.error 後 throw でプロセス終了。
            // PKI/admin kubeconfig が無ければ CP も kanata 接続も成立しないため、
            // フォールバックせず即終了することで不整合状態を防ぐ。
            do {
                try PKIBootstrapper.ensurePKI(
                    pkiDir: cpPkiDir,
                    apiserverIP: apiserverIP,
                    etcdIP: etcdIP,
                    logger: logger
                )
                logger.info("kanata: PKI 生成完了", metadata: ["pkiDir": .string(cpPkiDir)])

                try AdminKubeconfig.generate(
                    pkiDir: cpPkiDir,
                    apiserverIP: apiserverIP,
                    outPath: effectiveAdminKubeconfigPath,
                    clusterName: effectiveKubeClusterName,
                    contextName: effectiveContextName,
                    userName: effectiveKubeUserName,
                    logger: logger
                )
                logger.info(
                    "kanata: admin kubeconfig 生成完了",
                    metadata: ["path": .string(effectiveAdminKubeconfigPath)]
                )

                try KubeconfigMerger.mergeNonDestructive(
                    adminKubeconfigPath: effectiveAdminKubeconfigPath,
                    into: RunNode.defaultKubeconfigPath,
                    logger: logger
                )
                logger.info(
                    "kanata: kubeconfig 非破壊マージ完了",
                    metadata: ["merged_into": .string(RunNode.defaultKubeconfigPath)]
                )
            } catch {
                logger.error(
                    "kanata: self-host PKI/kubeconfig 生成に失敗しました — 起動を中止します",
                    metadata: ["error": .string("\(error)")]
                )
                throw error
            }

            // kanata 自身が接続に使う kubeconfig を admin.kubeconfig に差し替える。
            // `self.kubeconfig` は書き換えず effectiveKubeconfigPath ローカル変数で管理する。
            effectiveKubeconfigPath = effectiveAdminKubeconfigPath
            logger.info(
                "kanata: self-host モード — kubeconfig を admin.kubeconfig に差し替えます",
                metadata: ["path": .string(effectiveKubeconfigPath)]
            )
        } else {
            // 外部クラスタ参加モード: --kubeconfig 明示指定またはcontrolPlane=off。生成なし。
            effectiveKubeconfigPath = kubeconfig
        }

        // kubeConfig を変数に保持して cluster CA bytes を取り出す(M11 mTLS DI 用)。
        let kubeConfig = try KubeConfig.from(url: URL(fileURLWithPath: effectiveKubeconfigPath))
        guard let kubeClient = KubernetesClient(
            kubeConfig: kubeConfig,
            contextName: kubeContext.isEmpty ? nil : kubeContext
        ) else {
            logger.error("KubernetesClient init failed")
            throw ExitCode(1)
        }
        defer { try? kubeClient.syncShutdown() }

        // M11 mTLS: kubeconfig の cluster CA を取り出す。
        // kubeClient.config.trustRoots(NIOSSLTrustRoots)は SwiftkubeClient 内部で
        // パースされるが、KubeletServer に NIOSSLTrustRoots 型を渡すには NIOSSL が
        // 直接 import 必要。そのため PEM バイト列として渡し KubeletServer 内でパースする。
        // context → cluster → certificate-authority-data の順に取り出す。
        let clusterCAPEMBytes: [UInt8]? = {
            let targetContext = kubeContext.isEmpty ? kubeConfig.currentContext : kubeContext
            guard let ctx = kubeConfig.contexts?.first(where: { $0.name == targetContext })?.context,
                  let cluster = kubeConfig.clusters?.first(where: { $0.name == ctx.cluster })?.cluster
            else {
                logger.warning("M11 mTLS: could not resolve cluster from kubeconfig context")
                return nil
            }
            if let caData = cluster.certificateAuthorityData {
                logger.info("M11 mTLS: cluster CA from certificate-authority-data (\(caData.count) bytes)")
                return [UInt8](caData)
            }
            logger.warning("M11 mTLS: cluster has no certificate-authority-data, mTLS peer cert will be nil")
            return nil
        }()

        // M12 node identity: bootstrap-mode=on のとき、bootstrap token で client CSR を提出し
        // csrapprover による自動承認を待って node client cert を取得する。
        // 取得した x509 cert で RawRestClient を再生成し、以降の全コンポーネントに渡す。
        // bootstrap-mode=off(デフォルト)は admin kubeconfig を据え置き(回帰防止)。
        let rawRestClient: any RawRestClient
        if bootstrapMode == "on" {
            guard !bootstrapToken.isEmpty else {
                logger.error("kanata: bootstrap-mode=on requires --bootstrap-token")
                throw ExitCode(1)
            }
            logger.info("kanata: bootstrap-mode=on, starting client CSR bootstrap...")
            let (nodeCert, nodeKey) = try await clientCSRBootstrap(
                bootstrapToken: bootstrapToken,
                nodeName: nodeName,
                baseConfig: kubeClient.config,
                runDir: runDir,
                logger: Logger(label: "kanata.bootstrap")
            )
            // node client cert で x509 RawRestClient を生成(MTELG 強制済み)
            // admin kubeconfig の authentication を x509 に差し替えた新 config を作る
            let nodeConfig = KubernetesClientConfig(
                masterURL: kubeClient.config.masterURL,
                namespace: kubeClient.config.namespace,
                authentication: .x509(clientCertificate: nodeCert, clientKey: nodeKey),
                trustRoots: kubeClient.config.trustRoots,
                insecureSkipTLSVerify: kubeClient.config.insecureSkipTLSVerify,
                timeout: kubeClient.config.timeout,
                redirectConfiguration: kubeClient.config.redirectConfiguration
            )
            rawRestClient = try KubernetesRawRestClient(config: nodeConfig, logger: logger)
            logger.info(
                "kanata: bootstrap-mode=on, node client cert acquired",
                metadata: ["node": .string(nodeName)]
            )
        } else {
            // off = admin kubeconfig をそのまま使う(M1〜M11 互換、回帰防止)
            rawRestClient = try KubernetesRawRestClient(
                config: kubeClient.config,
                logger: logger
            )
            logger.info("kanata: bootstrap-mode=off, using admin kubeconfig")
        }

        // shimBinary が空の場合は kanata と同ディレクトリの kanata-pod-shim を使う
        let resolvedShimBinary: String
        if shimBinary.isEmpty {
            let execDir = URL(fileURLWithPath: CommandLine.arguments[0])
                .deletingLastPathComponent().path
            resolvedShimBinary = "\(execDir)/kanata-pod-shim"
        } else {
            resolvedShimBinary = shimBinary
        }
        logger.info("PodRuntime: shim binary", metadata: ["path": .string(resolvedShimBinary)])

        // M23 Stage C: pod-host モード判定。on のとき in-process で vmnet network を 1 つ所有する。
        let inProcessPodHost = (podHostMode == "on")

        // PodRuntime を構築する。PKI/CP 起動より前に作るのは、in-process モードで vmnet network を
        // 早期に生成し read-back 値を割当 subnet と照合する (ADR-0022 §subnet/PKI 再配線) ため。
        // 同一 PodRuntimeImpl を後段でもそのまま使うので network 予約は 1 つに保たれる。
        let resolvedKanataBin = try ExecutableResolver.resolveKanata(argv0: CommandLine.arguments[0])
        let resolvedProbeDirEarly = try ProbePathResolver.resolve(
            explicit: probeBinDir,
            kanataBinaryPath: resolvedKanataBin,
            baseDir: FileManager.default.currentDirectoryPath
        )
        if inProcessPodHost {
            logger.info("kanata: pod-host-mode=on — in-process pod-host (vmnet reservation 1/cluster)")
        }
        let podRuntime = PodRuntimeImpl(
            shimBinary: resolvedShimBinary,
            kernelPath: kernelPath,
            artifactsDir: artifactsDir,
            probeBinDir: resolvedProbeDirEarly,
            netdService: netdService,
            runDir: runDir,
            podSubnet: podSubnet,
            inProcessMode: inProcessPodHost,
            vmnetSubnet: podSubnet,
            logger: Logger(label: "kanata.runtime")
        )

        // subnet 整合 / read-back 検証。
        //   - pod-host-mode=on (ADR-0022): run-node が所有する vmnet network の read-back subnet を
        //     割当 subnet (podSubnet = descriptor.subnet) と照合する。一致しなければ証明書 IP が
        //     ズレるため fail-fast する (silent 不整合は厳禁)。netd XPC は使わない。
        //   - pod-host-mode=off (レガシー): 従来どおり netd XPC で実 subnet を取得し podSubnet に整合する。
        if inProcessPodHost {
            guard let actualSubnet = await podRuntime.actualSubnet() else {
                logger.error(
                    "kanata: pod-host-mode=on だが vmnet network の作成に失敗しました — 起動を中止します。真因は VmnetNetworkOwner.create の throw です (どの vmnet API がどの status で失敗したかは直前の \"PodRuntime: vmnet network create failed\" ログ行の message / status_raw を参照)。確認: macOS 26 / vm.entitlements 署名 / vmnet 予約枯渇"
                )
                // vmnet network 作成失敗時: ネットワークが確立していないため解放不要。
                // throw ExitCode は Darwin.exit に変換されるため ARC deinit を保証しない。
                // ただし network が未確立なので stopAllPods の呼び出しは不要。
                throw ExitCode(1)
            }
            if actualSubnet != podSubnet {
                // 割当 subnet と read-back が不一致。PKI は割当 subnet で生成済みのため証明書 IP がズレる。
                // 黙って続行せず fail-fast する (ADR-0022: hint==actual 前提が崩れたら気づける)。
                logger.error(
                    "kanata: vmnet read-back subnet が割当 subnet と不一致 — PKI 証明書 IP がズレるため起動を中止します",
                    metadata: [
                        "assigned": .string(podSubnet),
                        "actual": .string(actualSubnet),
                    ]
                )
                // vmnet network は作成済み(actualSubnet が non-nil)なので CFRelease のために解放が必要。
                // throw ExitCode は Darwin.exit に変換されるため ARC deinit を保証しない。
                // stopAllPods(gracePeriodSeconds: 0) が vmnet network を解放する唯一の安全経路。
                await podRuntime.stopAllPods(gracePeriodSeconds: 0)
                logger.info("kanata: early-exit — vmnet network を解放しました (subnet 不一致)")
                throw ExitCode(1)
            }
            logger.info(
                "kanata: vmnet read-back subnet は割当 subnet と一致 (pod-host)",
                metadata: ["subnet": .string(actualSubnet)]
            )
        } else if let actualSubnet = await queryNetdSubnet(
            serviceName: netdService, timeoutSeconds: 5, logger: logger
        ) {
            // レガシー: netd が vmnet から実際に割り当てた subnet を取得し podSubnet に整合する。
            if actualSubnet != podSubnet {
                logger.warning("kanata: podSubnet を netd の実 subnet に整合する", metadata: [
                    "requested": .string(podSubnet),
                    "actual": .string(actualSubnet),
                ])
                podSubnet = actualSubnet
            } else {
                logger.info("kanata: podSubnet は netd 実 subnet と一致", metadata: ["subnet": .string(actualSubnet)])
            }
        } else {
            logger.info("kanata: netd subnet 未取得 — CLI podSubnet を使用", metadata: ["podSubnet": .string(podSubnet)])
        }

        // Z: host TCP proxy 起動 — podSubnet 確定後に apiserverIP (.2) を導出し、
        // 127.0.0.1:6443 → apiserverIP:6443 の raw TCP proxy を非同期で起動する。
        // controlPlane=on (self-host) のときのみ意味を持つが、off でも無害なので常に起動する。
        // bind 失敗は APIServerProxy.run() 内で warning のみ出して継続する(致命にしない)。
        if isSelfHostMode {
            let proxySubnetParts = podSubnet.components(separatedBy: ".")
            let proxySubnetPrefix = proxySubnetParts.count == 4
                ? "\(proxySubnetParts[0]).\(proxySubnetParts[1]).\(proxySubnetParts[2])"
                : "192.168.200"
            let proxyApiserverIP = cpApiserverIP.isEmpty ? "\(proxySubnetPrefix).2" : cpApiserverIP
            let proxy = APIServerProxy(
                apiserverIP: proxyApiserverIP,
                logger: Logger(label: "kanata.apiproxy")
            )
            Task {
                await proxy.run()
            }
            logger.info(
                "kanata: APIServerProxy started",
                metadata: ["apiserverIP": .string(proxyApiserverIP)]
            )
        }

        // M16 CP 埋め込み: podSubnet 確定後(netd 整合済み)、StaticPodSource 初期化前に
        // CP manifest を展開する。IP 導出は確定後の podSubnet を使うため、この位置に置く。
        // --static-pod-path が明示指定されている場合は既存ディレクトリを優先し、埋め込み展開は行わない
        // (M13 e2e の回帰防止: cp-bootstrap.sh が生成したディレクトリを上書きしない)。
        // M18 CoreDNS: dnsIP と dnsConfigDir は podSubnet 確定後に導出し、
        // GatewayVM 構築(applyDNSZone の配送先)と ProxyReconciler(ServiceProxyController)
        // にも渡す必要があるため、controlPlane ブロックの外で先に計算する。
        let subnetPartsForDNS = podSubnet.components(separatedBy: ".")
        let subnetPrefixForDNS = subnetPartsForDNS.count == 4
            ? "\(subnetPartsForDNS[0]).\(subnetPartsForDNS[1]).\(subnetPartsForDNS[2])"
            : "192.168.200"
        let coreDNSIP = cpDnsIP.isEmpty ? "\(subnetPrefixForDNS).4" : cpDnsIP
        let coreDNSConfigDir = cpDnsConfigDir.isEmpty ? "\(runDir)/coredns" : cpDnsConfigDir

        let effectiveStaticPodPath: String?
        if !staticPodPath.isEmpty {
            // 明示指定された場合はそのまま使う
            effectiveStaticPodPath = staticPodPath
            logger.info("kanata: static-pod-path 明示指定 — 埋め込み CP materialize をスキップ",
                        metadata: ["path": .string(staticPodPath)])
        } else if controlPlane == "on" {
            // podSubnet の先頭 3 オクテットから .2/.3 を導出する。
            // 例: "192.168.200.0" → apiserver "192.168.200.2", etcd "192.168.200.3"
            let subnetParts = podSubnet.components(separatedBy: ".")
            let subnetPrefix = subnetParts.count == 4
                ? "\(subnetParts[0]).\(subnetParts[1]).\(subnetParts[2])"
                : "192.168.200"
            let apiserverIP = cpApiserverIP.isEmpty ? "\(subnetPrefix).2" : cpApiserverIP
            let etcdIP = cpEtcdIP.isEmpty ? "\(subnetPrefix).3" : cpEtcdIP
            do {
                // CoreDNS config dir (Corefile + cluster.hosts) を materialize より前に準備する。
                // virtiofs は startPod 時点のディレクトリをマウントするため、static pod 起動前に用意が必要。
                try prepareCoreDNSConfigDir(at: coreDNSConfigDir, logger: logger)

                _ = try ControlPlaneStaticPods.materialize(
                    into: cpManifestDir,
                    parameters: .init(
                        apiserverIP: apiserverIP,
                        etcdIP: etcdIP,
                        pkiDir: cpPkiDir,
                        k8sVersion: cpK8sVersion,
                        etcdVersion: cpEtcdVersion,
                        coreDNSIP: coreDNSIP,
                        coreDNSConfigDir: coreDNSConfigDir,
                        coreDNSVersion: cpCoreDNSVersion
                    ),
                    logger: logger
                )
                logger.info(
                    "CP embedded manifests materialized to \(cpManifestDir) (apiserver=\(apiserverIP) etcd=\(etcdIP) dns=\(coreDNSIP))"
                )
                effectiveStaticPodPath = cpManifestDir
            } catch {
                logger.error("kanata: CP manifest materialize 失敗 — static pod を無効化して継続",
                             metadata: ["error": .string("\(error)")])
                effectiveStaticPodPath = nil
            }
        } else {
            // controlPlane == "off" かつ --static-pod-path 未指定 → static pod 無効
            effectiveStaticPodPath = nil
            logger.info("kanata: controlPlane=off かつ static-pod-path 未指定 — static pod 無効")
        }

        let kanataConfig = KanataConfig(
            nodeName: nodeName,
            kubeconfigPath: effectiveKubeconfigPath,
            kubeletPort: kubeletPort,
            staticPodPath: effectiveStaticPodPath
        )

        let nodeController = NodeController(
            config: kanataConfig,
            nodeClient: kubeClient,
            leaseClient: kubeClient,
            rawRestClient: rawRestClient,
            logger: logger
        )

        // podRuntime は上流 (read-back 検証ブロック) で既に構築済み。
        let resolver = Resolver(
            configMapClient: kubeClient,
            secretClient: kubeClient,
            runDir: runDir,
            nodeName: nodeName,
            logger: Logger(label: "kanata.resolver")
        )

        // effectiveStaticPodPath が確定している場合のみ StaticPodSource を初期化する。
        // nil の場合は static pod 機能を無効にする(回帰防止)。
        // effectiveStaticPodPath は上記の CP materialize ブロックで決定される:
        //   - --static-pod-path 明示指定 → そのパス
        //   - controlPlane=on           → cpManifestDir (materialize 先)
        //   - controlPlane=off かつ未指定 → nil
        let staticPodSource: (any StaticPodEventSource)?
        if let spPath = kanataConfig.staticPodPath {
            logger.info("kanata: static pod path set", metadata: ["path": .string(spPath)])
            staticPodSource = StaticPodSource(
                manifestDir: spPath,
                nodeName: nodeName,
                mirrorClient: kubeClient,
                logger: Logger(label: "kanata.staticpodsource")
            )
        } else {
            staticPodSource = nil
            logger.info("kanata: static pod path not set — static pod feature disabled")
        }

        let podController = PodController(
            config: kanataConfig,
            podClient: kubeClient,
            eventClient: kubeClient,
            rawRestClient: rawRestClient,
            podRuntime: podRuntime,
            resolver: resolver,
            execRunner: podRuntime,
            restarter: podRuntime,
            staticPodSource: staticPodSource,
            mirrorPodClient: kubeClient,
            logger: Logger(label: "kanata.podcontroller")
        )

        // F2/F5: auth-mode による認証・認可レビュアーの生成。
        //   none    → reviewer/accessReviewer ともに nil(全無認証、回帰防止)
        //   enforce → TokenReviewer のみ(authenticated 確認)
        //   rbac    → TokenReviewer + SubjectAccessReviewer(401 + 403)
        let tokenReviewer: (any TokenReviewer)?
        let accessReviewer: (any AccessReviewer)?
        switch authMode {
        case "enforce":
            tokenReviewer = KubeTokenReviewer(
                rawRestClient: rawRestClient,
                logger: Logger(label: "kanata.tokenreviewer")
            )
            accessReviewer = nil
            logger.info("kanata: auth-mode=enforce, TokenReview API enabled")
        case "rbac":
            tokenReviewer = KubeTokenReviewer(
                rawRestClient: rawRestClient,
                logger: Logger(label: "kanata.tokenreviewer")
            )
            accessReviewer = KubeSubjectAccessReviewer(
                rawRestClient: rawRestClient,
                logger: Logger(label: "kanata.accessreviewer")
            )
            logger.info("kanata: auth-mode=rbac, TokenReview + SubjectAccessReview enabled")
        default:
            tokenReviewer = nil
            accessReviewer = nil
            logger.info("kanata: auth-mode=none, authentication disabled")
        }

        // F3/F4: csr-mode on のとき CSRManager.bootstrap() で最初の cert を取得し、
        // ServingCertHolder を生成して KubeletServer に渡す。
        // off(デフォルト)は servingCertHolder = nil → 自己署名経路を維持(回帰防止)。
        let servingCertHolder: ServingCertHolder?
        let csrManager: CSRManager?
        if csrMode == "on" {
            logger.info("kanata: csr-mode=on, bootstrapping CSR...")
            // 一時的な自己署名 cert で holder を初期化し bootstrap 後に CSR cert に差し替える
            let ip = primaryIPv4Address() ?? "127.0.0.1"
            let holder = try CSRManager.makeHolder(ip: ip)
            let mgr = CSRManager(
                nodeName: nodeName,
                rawRestClient: rawRestClient,
                holder: holder,
                runDir: runDir,
                logger: Logger(label: "kanata.csrmanager")
            )
            // bootstrap は同期(承認待ち最大 60s)。失敗したら kanata 起動を fail させる。
            try await mgr.bootstrap()
            logger.info("kanata: csr-mode=on, CSR bootstrap complete")
            servingCertHolder = holder
            csrManager = mgr
        } else {
            servingCertHolder = nil
            csrManager = nil
            logger.info("kanata: csr-mode=off, self-signed TLS")
        }

        let serverConfig = KubeletServerConfig(port: kubeletPort)
        let kubeletServer = KubeletServer(
            config: serverConfig,
            logger: logger,
            podLogIndex: podController,
            logsBaseDir: runDir,
            execRunner: podRuntime,
            portForwardIndex: podRuntime,
            metricsProvider: podRuntime,
            tokenReviewer: tokenReviewer,
            accessReviewer: accessReviewer,
            nodeName: nodeName,
            servingCertHolder: servingCertHolder,
            // M11 mTLS: kubeconfig の cluster CA(PEM バイト列)を KubeletServer に DI する。
            // KubeletServer.start() 内で NIOSSLCertificate にパースして optionalVerification を設定。
            // nil の場合は client cert 検証を行わない(回帰防止)。
            clusterCAPEMBytes: clusterCAPEMBytes
        )

        // ゲートウェイ VM を起動する。NAT カーネルが存在する場合のみ起動し、
        // 存在しない場合は警告を出してスキップする (ClusterIP/DNS は未対応になるが
        // Pod の起動自体は継続できる)。
        let gatewayVM = GatewayVM(
            natKernelPath: natKernelPath,
            podSubnet: podSubnet,
            podRuntime: podRuntime,
            runDir: runDir,
            coreDNSConfigDir: coreDNSConfigDir,
            imagesDir: "\(artifactsDir)/images",
            logger: Logger(label: "kanata.gateway")
        )
        // ゲートウェイ VM + 制御ループはバックグラウンドで起動する。
        // Node 登録/Ready をブロックしないこと(gateway boot は image pull + VM boot で時間がかかる)。
        // Task クロージャが mutating self をキャプチャできないため、使う値をローカルにコピーする。
        let capturedPodSubnet = podSubnet
        let capturedCoreDNSIP = coreDNSIP
        Task {
            do {
                try await gatewayVM.ensureRunning()
                logger.info("kanata: gateway VM ready")
            } catch {
                logger.error("kanata: gateway VM boot failed — ClusterIP routing unavailable",
                             metadata: ["error": .string("\(error)")])
                return  // gateway 不在なら制御ループは起動しない
            }
            // .5 を gateway VM IP に割り当てる (.1=host bridge 衝突回避, Z: IPスキーム)
            let subnetParts = capturedPodSubnet.components(separatedBy: ".")
            let gatewayIP = subnetParts.count == 4
                ? "\(subnetParts[0]).\(subnetParts[1]).\(subnetParts[2]).5"
                : "192.168.210.5"
            let serviceProxyController = ServiceProxyController(
                serviceClient: kubeClient,
                endpointSliceClient: RawEndpointSliceClient(rawRestClient: rawRestClient),
                gatewayControl: gatewayVM,
                clusterDNS: "10.96.0.10",
                gatewayIP: gatewayIP,
                coreDNSIP: capturedCoreDNSIP,
                logger: Logger(label: "kanata.proxy")
            )
            logger.info("kanata: ServiceProxyController started", metadata: ["gatewayIP": .string(gatewayIP)])
            await serviceProxyController.run()
        }

        // NodeController / PodController / KubeletServer / CSRManager を即座に並行起動
        // (gateway boot を待たない)
        let capturedCsrManager = csrManager
        let capturedStaticPodSource = staticPodSource
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await nodeController.start()
            }
            group.addTask {
                try await podController.start()
            }
            group.addTask {
                try await kubeletServer.start()
            }
            if let mgr = capturedCsrManager {
                group.addTask {
                    await mgr.run()
                }
            }
            // static pod ソースの FSEvents 監視ループ。
            // PodController 内の runStaticPodLoop がイベントを消費するが、
            // ソース側の run() もここで起動して manifest ディレクトリの watch を開始する。
            if let source = capturedStaticPodSource, let sps = source as? StaticPodSource {
                group.addTask {
                    await sps.run()
                }
            }
            // SIGTERM / SIGINT graceful shutdown:
            //   launchd bootout が SIGTERM を送る。受信時に管理下の全 pod VM を停止してから
            //   メインループをキャンセルする。これにより pod-shim が vmnet を解放した後に
            //   netd を停止できる(DeleteCluster の bootout 順序: node → netd)。
            // signal(SIG*, SIG_IGN) で default disposition(即終了)を先に無効化してから
            // DispatchSource でハンドルする (kanata-netd と同一パターン)。
            group.addTask {
                signal(SIGTERM, SIG_IGN)
                signal(SIGINT, SIG_IGN)
                // .global() を使う理由: 起動タスク群が main queue をブロックすると
                // .main で SIGTERM ハンドラが滞留し launchd ExitTimeout(300s)を超過して
                // SIGKILL → vmnet leak になりうる。.global() で即時配送を保証する。
                // cont.resume() は一度だけ呼ばれる: handler 内で両 source を cancel() した後に
                // resume() するため二重呼び出しは起きない。
                let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
                let sigintSource  = DispatchSource.makeSignalSource(signal: SIGINT,  queue: .global())
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let handler: () -> Void = {
                        sigtermSource.cancel()
                        sigintSource.cancel()
                        cont.resume()
                    }
                    sigtermSource.setEventHandler(handler: handler)
                    sigintSource.setEventHandler(handler: handler)
                    sigtermSource.resume()
                    sigintSource.resume()
                }
            }
            do {
                try await group.next()
                group.cancelAll()
            } catch {
                group.cancelAll()
                logger.error("kanata error: \(error)")
                throw error
            }
        }

        // graceful shutdown: 全 pod VM を停止してから終了する。
        // launchd の ExitTimeout(300s、nodePlistContent の nodeExitTimeoutSeconds 参照)内に収まるよう
        // gracePeriodSeconds=30 で停止する。pod-host 統合により 1 プロセスが多数の pod VM を抱えるが、
        // stopAllPods 内部は並列 stop のため pod 数増でも 300s 以内に収まる前提。
        // これにより vmnet network を CFRelease した後に DeleteCluster が終了できる。
        logger.info("kanata: graceful shutdown — stopping all pod VMs")
        await podRuntime.stopAllPods(gracePeriodSeconds: 30)
        logger.info("kanata: all pod VMs stopped")

        await nodeController.shutdown()
        logger.info("kanata stopped")
    }
}

// MARK: - CoreDNS config dir 準備 (M18: CoreDNS static pod 移設)

/// CoreDNS 設定ディレクトリを作成し、Corefile と空の cluster.hosts を書く。
/// `ControlPlaneStaticPods.materialize()` より前に呼ぶこと。
/// virtiofs は startPod 時点のディレクトリスナップショットをマウントするため、
/// CoreDNS Pod の startPod より前にディレクトリとファイルを用意しておく必要がある。
///
/// Corefile 内容は GatewayVM.prepareCoreDNSConfigDir() と同一。
/// forward / fallthrough を省く理由は GatewayVM のコメント参照(ADR-0011)。
private func prepareCoreDNSConfigDir(at configDir: String, logger: Logger) throws {
    let fm = FileManager.default
    try fm.createDirectory(atPath: configDir, withIntermediateDirectories: true)

    let corefilePath = "\(configDir)/Corefile"
    let hostsPath = "\(configDir)/cluster.hosts"

    // Corefile: cluster.hosts を hosts プラグインで読む (cluster DNS 専用)。
    // forward / fallthrough は意図的に省く:
    //   - ゲートウェイ VM の default route は .1(自分自身)のため 8.8.8.8 等に到達不可。
    //   - forward を残すと non-cluster 名(curl/musl の search 反復クエリ)が転送されて
    //     タイムアウトし、curl が解決を諦める(T3 失敗の根因)。
    //   - fallthrough を省くことで hosts に無い名前は即 NXDOMAIN を返す。
    //     musl の search 反復が速く回り FQDN(hosts にある)に到達できる。
    // 外部名前解決は M8 エグレス課題(ADR-0011)で対応予定。
    let corefile = """
    . {
        hosts /etc/coredns/cluster.hosts {
            ttl 30
            reload 5s
        }
        cache 30
        errors
        log . {class error}
    }
    """
    try corefile.write(toFile: corefilePath, atomically: true, encoding: .utf8)

    // 空の hosts ファイル (まだ ClusterIP エントリがない初期状態)
    if !fm.fileExists(atPath: hostsPath) {
        try "".write(toFile: hostsPath, atomically: true, encoding: .utf8)
    }

    logger.debug("kanata: CoreDNS config dir prepared", metadata: ["dir": .string(configDir)])
}

// MARK: - netd subnet 問い合わせ (M14: subnet 自動整合; §G-5: per-cluster service 名)

/// netd (launchd Mach service) に問い合わせて vmnet が実際に割り当てた subnet を取得する。
/// `timeoutSeconds` 以内に応答がない、netd 未起動、旧 netd (subnet 未返却) の場合は nil を返す。
/// `serviceName` は per-cluster `ClusterPaths.netdServiceName` を渡す (ADR §G-5)。
/// best-effort: 失敗しても起動を止めないこと。
@available(macOS 26.0, *)
private func queryNetdSubnet(serviceName: String, timeoutSeconds: Int, logger: Logger) async -> String? {
    await withTaskGroup(of: String?.self) { group in
        group.addTask {
            do {
                return try await NetdClient(serviceName: serviceName).getNetworkBlob().subnet
            } catch {
                logger.warning("kanata: netd subnet 問い合わせ失敗", metadata: ["error": .string("\(error)")])
                return nil
            }
        }
        group.addTask {
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first.flatMap { $0.isEmpty ? nil : $0 }
    }
}
