import ArgumentParser
import ClusterManager
import ControlPlane
import Foundation
import GatewayVM
import KanataCore
import KubeletServer
import Logging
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

    // MARK: - Cluster-aware flag (ADR §C-6, §G-1)

    /// per-cluster 名。launchd から起動される内部コマンドのため必須。
    @Option(help: "Cluster name (required when launched by launchd).")
    var cluster: String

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

    @Option(help: "Directory for OCI image cache and rootfs images.")
    var artifactsDir: String = ".artifacts"

    @Option(help: "Directory containing the kanata-probe binary (default: auto-detect brew/dev layout).")
    var probeBinDir: String = ""

    @Option(help: "Directory containing the gw-image OCI layout (default: auto-detect brew/dev layout).")
    var gwImageDir: String = ""

    // デフォルトは ~/.kanata/run (非 root で書ける)。M8 launchd 化後は /var/run/kanata に変更。
    @Option(help: "Run directory for shim sockets and PID files (default: ~/.kanata/run).")
    var runDir: String = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.kanata/run"

    @Option(help: "vmnet subnet base address for Pod IPs (e.g. 192.168.200.0).")
    var podSubnet: String = "192.168.200.0"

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

        // per-cluster PKI/kubeconfig 生成で使うパス。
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
        if podSubnet == RunNode.defaultPodSubnet { podSubnet = desc.subnet }
        if kubeletPort == RunNode.defaultKubeletPort { kubeletPort = desc.kubeletPort }

        // per-cluster admin kubeconfig / kubeconfig 名前 (ADR §E-2)
        let effectiveAdminKubeconfigPath = paths.adminKubeconfigPath
        let effectiveContextName = paths.contextName
        let effectiveKubeClusterName = paths.kubeClusterName
        let effectiveKubeUserName = paths.kubeUserName

        // launchd / 手動 / e2e 全経路で run-dir を保証する(e2e スクリプトの mkdir に頼らない)。
        try? FileManager.default.createDirectory(atPath: runDir, withIntermediateDirectories: true)

        bootstrapLogging()
        let logger = Logger(label: "kanata")
        logger.info("kanata \(KanataVersion.current) starting", metadata: ["node": .string(nodeName)])

        // ADR-0022 (M23 Stage C): --cluster は必須。常に self-host モード (ADR §G-4)。
        let isSelfHostMode = true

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
                    outPath: effectiveAdminKubeconfigPath,
                    clusterName: effectiveKubeClusterName,
                    contextName: effectiveContextName,
                    userName: effectiveKubeUserName,
                    serverPort: desc.apiserverProxyPort,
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

        // PodRuntime を構築する。PKI/CP 起動より前に作るのは、vmnet network を早期に生成し
        // read-back 値を割当 subnet と照合する (ADR-0022 §subnet/PKI 再配線) ため。
        // 同一 PodRuntimeImpl を後段でもそのまま使うので network 予約は 1 つに保たれる。
        let resolvedKanataBin = try ExecutableResolver.resolveKanata(argv0: CommandLine.arguments[0])
        let resolvedProbeDirEarly = try ProbePathResolver.resolve(
            explicit: probeBinDir,
            kanataBinaryPath: resolvedKanataBin,
            baseDir: FileManager.default.currentDirectoryPath
        )
        let podRuntime = PodRuntimeImpl(
            kernelPath: kernelPath,
            artifactsDir: artifactsDir,
            probeBinDir: resolvedProbeDirEarly,
            runDir: runDir,
            podSubnet: podSubnet,
            vmnetSubnet: podSubnet,
            logger: Logger(label: "kanata.runtime")
        )

        // subnet 整合 / read-back 検証 (ADR-0022):
        // run-node が所有する vmnet network の read-back subnet を割当 subnet と照合する。
        // 一致しなければ証明書 IP がズレるため fail-fast する (silent 不整合は厳禁)。
        guard let actualSubnet = await podRuntime.actualSubnet() else {
            logger.error(
                "kanata: vmnet network の作成に失敗しました — 起動を中止します。真因は VmnetNetworkOwner.create の throw です (どの vmnet API がどの status で失敗したかは直前の \"PodRuntime: vmnet network create failed\" ログ行の message / status_raw を参照)。確認: macOS 26 / vm.entitlements 署名 / vmnet 予約枯渇"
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

        // Z: host TCP proxy 起動 — podSubnet 確定後に apiserverIP (.2) を導出し、
        // 127.0.0.1:6443 → apiserverIP:6443 の raw TCP proxy を非同期で起動する。
        // controlPlane=on (self-host) のときのみ意味を持つが、off でも無害なので常に起動する。
        // bind 失敗は APIServerProxy.run() 内で warning のみ出して継続する(致命にしない)。
        if isSelfHostMode {
            let capturedPodRuntime = podRuntime
            let proxy = APIServerProxy(
                execRunner: podRuntime,
                findApiserverPodUID: {
                    await capturedPodRuntime.findPodUID(containerName: "kube-apiserver")
                },
                listenPort: Int32(desc.apiserverProxyPort),
                logger: Logger(label: "kanata.apiproxy")
            )
            Task {
                await proxy.run()
            }
            logger.info("kanata: APIServerProxy started (exec-based tunnel)")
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

        // MARK: - 共有サービス: auth レビュアー (全ノード共通)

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

        // MARK: - 共有サービス: GwImageDir 解決前に全ノード名リストを確定 (N-9 SAN 用)

        // SAN に含める全ノード名リスト。csrMode=on / 自己署名いずれでも使う。
        // desc.nodes が確定するのは ClusterDescriptor ロード後なので、ここで計算する。
        let allNodeNames: [String] = desc.nodes.map { $0.name }

        // MARK: - 共有サービス: CSR は per-node で生成 (N-9)

        // F3/F4: csr-mode on のとき CSRManager を各ノード分生成し bootstrap する。
        // off(デフォルト)は全ノード servingCertHolder = nil → 自己署名経路(回帰防止)。
        //
        // per-node 分離の理由: 各 KubeletServer は別ポートで listen するため、
        // サーバ証明書の SAN には少なくとも自ノード名が含まれる必要がある。
        // 複数ノードを同一 cert で兼ねる場合は additionalDNSNames に他ノード名を列挙する。
        //
        // bootstrap は全ノード直列(承認待ちは最大 60s × ノード数)。
        // 将来は並列化も可能だが v1 では単純化のため直列とする。
        struct PerNodeCSR {
            let holder: ServingCertHolder
            let manager: CSRManager
        }
        var perNodeCSRMap: [String: PerNodeCSR] = [:]  // nodeName → CSR

        if csrMode == "on" {
            logger.info("kanata: csr-mode=on, bootstrapping CSR per-node...")
            let ip = primaryIPv4Address() ?? "127.0.0.1"
            // 他ノード名も SAN に含める(N-12 と同方針: 全ノード名を SAN に列挙)
            let additionalDNSNames = allNodeNames

            for nodeDesc in desc.nodes {
                let nodeTag = nodeDesc.name
                logger.info("kanata: CSR bootstrap for node",
                            metadata: ["node": .string(nodeTag)])
                let holder = try CSRManager.makeHolder(ip: ip, additionalDNSNames: additionalDNSNames)
                let mgr = CSRManager(
                    nodeName: nodeDesc.name,
                    rawRestClient: rawRestClient,
                    holder: holder,
                    runDir: runDir,
                    additionalDNSNames: additionalDNSNames,
                    logger: Logger(label: "kanata.csrmanager.\(nodeTag)")
                )
                try await mgr.bootstrap()
                logger.info("kanata: CSR bootstrap complete",
                            metadata: ["node": .string(nodeTag)])
                perNodeCSRMap[nodeDesc.name] = PerNodeCSR(holder: holder, manager: mgr)
            }
        } else {
            logger.info("kanata: csr-mode=off, self-signed TLS")
        }

        // MARK: - 共有サービス: GwImageDir 解決 (全ノード共通)

        // gw-image OCI Layout を解決する。plist が --gw-image-dir で絶対値を渡していればそれを使い、
        // 空(直接起動など)の場合は brew/dev レイアウトから自動検出する。見つからなくても gateway は
        // レジストリ pull にフォールバックできるため fail-fast しない。
        let resolvedGwImageDir = (try? GwImagePathResolver.resolve(
            explicit: gwImageDir,
            kanataBinaryPath: resolvedKanataBin,
            baseDir: FileManager.default.currentDirectoryPath
        )) ?? ""

        // MARK: - per-node スタック構築 (ADR-0023 D-4)
        //
        // desc.nodes 配列をループして、各ノードに対応する
        // NodeController / PodController / KubeletServer / GatewayVM を生成する。
        // 現状 desc.nodes が1件(ホストノードのみ)のとき、既存の挙動と完全に同一になるように構成する。

        /// 1ノード分のコンポーネント群をまとめた型。
        struct PerNodeStack {
            let nodeDescriptor: NodeDescriptor
            let nodeController: NodeController
            let podController: PodController
            let kubeletServer: KubeletServer
            let gatewayVM: GatewayVM
            let staticPodSource: (any StaticPodEventSource)?
        }

        var perNodeStacks: [PerNodeStack] = []

        // 全ノードの gateway IP を pod 払い出しより前に同期予約する(IP 衝突防止)。
        // allocateIP が 6...254 をスキャンする前に allocatedIPs へ登録しておくことで、
        // GatewayVM.ensureRunning() の遅延 Task と static pod の動的 IP 払い出しのレースを回避する。
        for nodeDesc in desc.nodes {
            await podRuntime.reserveGatewayIP(nodeDesc.gatewayIP)
        }

        // control-plane taint は worker が存在する場合のみ付与する(kind 準拠)。
        // single-node(CP のみ)クラスタでは taint を外し、通常 pod が CP ノードへ
        // スケジュールできるようにする(e2e T6 単ノード egress 回帰の根本対策)。
        let hasWorker = desc.nodes.contains { $0.role == .worker }

        for nodeDesc in desc.nodes {
            let nodeTag = nodeDesc.name  // ログ識別子

            // ノード固有の KanataConfig を生成する。
            // staticPodPath はホストノード(control-plane)のみに持たせる。
            // worker ノードは static pod を持たない(ADR-0023 D-1)。
            let nodeStaticPodPath: String? = nodeDesc.role == .controlPlane ? effectiveStaticPodPath : nil
            let nodeKanataConfig = KanataConfig(
                nodeName: nodeDesc.name,
                kubeconfigPath: effectiveKubeconfigPath,
                // N-8: NodeController の daemonEndpoints.kubeletEndpoint.Port 広告に使う。
                // KubeletServer の実際の bind は KubeletServerConfig.port(下記)が担うため、
                // KanataConfig.kubeletPort は広告専用の値として per-node ポートを渡す(N-9 対応済み)。
                kubeletPort: nodeDesc.kubeletPort,
                staticPodPath: nodeStaticPodPath
            )

            let nc = NodeController(
                config: nodeKanataConfig,
                nodeClient: kubeClient,
                leaseClient: kubeClient,
                rawRestClient: rawRestClient,
                // NodeController 内部で config.nodeName を Logger のメタデータに付与する(N-8)。
                logger: Logger(label: "kanata.nodecontroller"),
                isControlPlane: nodeDesc.role == .controlPlane,
                applyControlPlaneTaint: nodeDesc.role == .controlPlane && hasWorker
            )

            // podRuntime は上流 (read-back 検証ブロック) で既に構築済み(共有)。

            // serviceCIDR の第一ホストアドレスを kubernetes master Service ClusterIP として算出する。
            // 例: "10.96.0.0/12" → network base 10.96.0.0 + 1 = "10.96.0.1"
            // (PKIBootstrapper も同値 "10.96.0.1" を apiserver SAN にハードコードしており一致する)
            let kubernetesServiceHost: String = {
                let cidr = desc.serviceCIDR  // e.g. "10.96.0.0/12"
                let parts = cidr.split(separator: "/", maxSplits: 1)
                guard parts.count == 2,
                      let prefixLen = Int(parts[1]), prefixLen >= 0, prefixLen <= 32
                else { return "10.96.0.1" }

                let ipStr = String(parts[0])
                let octets = ipStr.split(separator: ".").compactMap { UInt32($0) }
                guard octets.count == 4 else { return "10.96.0.1" }

                let raw = (octets[0] << 24) | (octets[1] << 16) | (octets[2] << 8) | octets[3]
                // ネットワークアドレスのマスク計算 (prefixLen=0 のとき mask=0)
                let mask: UInt32 = prefixLen == 0 ? 0 : (~UInt32(0)) << (32 - prefixLen)
                let networkBase = raw & mask
                let firstHost = networkBase + 1

                let o0 = (firstHost >> 24) & 0xFF
                let o1 = (firstHost >> 16) & 0xFF
                let o2 = (firstHost >> 8)  & 0xFF
                let o3 =  firstHost        & 0xFF
                return "\(o0).\(o1).\(o2).\(o3)"
            }()

            let resolver = Resolver(
                configMapClient: kubeClient,
                secretClient: kubeClient,
                runDir: runDir,
                nodeName: nodeDesc.name,
                logger: Logger(label: "kanata.resolver.\(nodeTag)"),
                kubernetesServiceHost: kubernetesServiceHost
            )

            // static pod source はホストノード(control-plane)のみ生成する。
            // effectiveStaticPodPath は上記の CP materialize ブロックで決定される。
            let nodeSps: (any StaticPodEventSource)?
            if let spPath = nodeKanataConfig.staticPodPath {
                logger.info("kanata: static pod path set",
                            metadata: ["node": .string(nodeTag), "path": .string(spPath)])
                nodeSps = StaticPodSource(
                    manifestDir: spPath,
                    nodeName: nodeDesc.name,
                    mirrorClient: kubeClient,
                    logger: Logger(label: "kanata.staticpodsource.\(nodeTag)")
                )
            } else {
                nodeSps = nil
                logger.info("kanata: static pod path not set — static pod feature disabled",
                            metadata: ["node": .string(nodeTag)])
            }

            // N-7 + N-5: gatewayUID を1回算出し、PodController(nodeContext)と GatewayVM(nodeUID)
            // の両方に同じ値を渡す(単一ソース契約)。
            let gatewayUID = "kanata-gateway-\(nodeDesc.name)"
            let pcNodeContext = NodeNetworkContext(
                gatewayIP: nodeDesc.gatewayIP,
                gatewayUID: gatewayUID
            )
            let pc = PodController(
                config: nodeKanataConfig,
                podClient: kubeClient,
                eventClient: kubeClient,
                rawRestClient: rawRestClient,
                podRuntime: podRuntime,
                resolver: resolver,
                nodeNetworkContext: pcNodeContext,
                execRunner: podRuntime,
                restarter: podRuntime,
                staticPodSource: nodeSps,
                mirrorPodClient: kubeClient,
                logger: Logger(label: "kanata.podcontroller.\(nodeTag)")
            )

            // N-9: ノードごとに別ポートで KubeletServer を listen させる。
            // KubeletServer は KubeletServerConfig.port を bind するため、
            // nodeDesc.kubeletPort を渡すだけで N インスタンスが別ポートで listen できる。
            // serving cert は per-node CSR holder を使う(csr-mode=on 時)。
            // csr-mode=off 時は自己署名を生成し、SAN に全ノード名を含める(N-12 と同方針)。
            let nodeServingCertHolder: ServingCertHolder?
            if csrMode == "on" {
                nodeServingCertHolder = perNodeCSRMap[nodeDesc.name]?.holder
            } else {
                // 自己署名: additionalDNSNames に全ノード名を渡して SAN を統一する。
                // KubeletServer.start() 内の generateSelfSignedCert がこれを使う。
                // ただし KubeletServer は certHolder=nil のとき内部で generateSelfSignedCert を
                // 呼ぶため、ここでは holder を渡さない(nil = 自己署名経路、回帰防止)。
                nodeServingCertHolder = nil
            }
            let nodeKubeletServerConfig = KubeletServerConfig(
                port: nodeDesc.kubeletPort,
                additionalDNSNames: allNodeNames
            )
            let ks = KubeletServer(
                config: nodeKubeletServerConfig,
                logger: Logger(label: "kanata.kubeletserver.\(nodeTag)"),
                podLogIndex: pc,
                logsBaseDir: runDir,
                execRunner: podRuntime,
                portForwardIndex: podRuntime,
                metricsProvider: podRuntime,
                tokenReviewer: tokenReviewer,
                accessReviewer: accessReviewer,
                nodeName: nodeDesc.name,
                servingCertHolder: nodeServingCertHolder,
                // M11 mTLS: kubeconfig の cluster CA(PEM バイト列)を KubeletServer に DI する。
                clusterCAPEMBytes: clusterCAPEMBytes
            )

            // N-5: GatewayVM に per-node の gatewayUID と gatewayIP を渡す。
            // gatewayUID は上で算出した単一ソース値を使い、PodController と一致させる。
            let gvm = GatewayVM(
                natKernelPath: natKernelPath,
                podSubnet: podSubnet,
                nodeUID: gatewayUID,
                gatewayIP: nodeDesc.gatewayIP,
                podRuntime: podRuntime,
                runDir: runDir,
                coreDNSConfigDir: coreDNSConfigDir,
                imagesDir: "\(artifactsDir)/images",
                gwImageDir: resolvedGwImageDir,
                logger: Logger(label: "kanata.gateway.\(nodeTag)")
            )

            perNodeStacks.append(
                PerNodeStack(
                    nodeDescriptor: nodeDesc,
                    nodeController: nc,
                    podController: pc,
                    kubeletServer: ks,
                    gatewayVM: gvm,
                    staticPodSource: nodeSps
                )
            )

            logger.info("kanata: per-node stack built",
                        metadata: [
                            "node": .string(nodeDesc.name),
                            "role": .string(nodeDesc.role.rawValue),
                            "kubeletPort": .string("\(nodeDesc.kubeletPort)"),
                            "gatewayIP": .string(nodeDesc.gatewayIP),
                        ])
        }

        // MARK: - ゲートウェイ VM + ServiceProxyController をバックグラウンドで起動
        //
        // N-6: 単一 ServiceProxyController に全ノードの GatewayVM を渡し fan-out する(ADR-0023 §150)。
        // - gateway boot は各ノード独立バックグラウンド Task。Node 登録/Ready をブロックしない。
        // - ServiceProxyController は boot 完了を待たずに起動し、informer watch を開始する。
        //   各 reconcile サイクルで ready でない gateway へ apply は自然にエラー吸収される。
        // - clusterDNS は ClusterDescriptor から取得(N-1 で確定した共有値)。
        let capturedCoreDNSIP = coreDNSIP
        let capturedClusterDNS = desc.clusterDNS
        let allGatewayVMs: [GatewayVM] = perNodeStacks.map { $0.gatewayVM }
        let capturedLogger = logger

        // 各ノードの GatewayVM を独立バックグラウンド Task で boot する。
        for stack in perNodeStacks {
            let capturedGatewayVM = stack.gatewayVM
            let capturedNodeTag = stack.nodeDescriptor.name
            Task {
                do {
                    try await capturedGatewayVM.ensureRunning()
                    capturedLogger.info("kanata: gateway VM ready",
                                        metadata: ["node": .string(capturedNodeTag)])
                } catch {
                    capturedLogger.error(
                        "kanata: gateway VM boot failed — ClusterIP routing unavailable",
                        metadata: [
                            "node": .string(capturedNodeTag),
                            "error": .string("\(error)"),
                        ]
                    )
                }
            }
        }

        // N-6: 単一 ServiceProxyController が全 gateway に nft を fan-out する。
        // 1セットの informer で watch し、N 個の gateway に適用することで watch 負荷を抑える。
        Task {
            let serviceProxyController = ServiceProxyController(
                serviceClient: kubeClient,
                endpointSliceClient: RawEndpointSliceClient(rawRestClient: rawRestClient),
                gatewayControls: allGatewayVMs,
                clusterDNS: capturedClusterDNS,
                coreDNSIP: capturedCoreDNSIP,
                logger: Logger(label: "kanata.proxy")
            )
            capturedLogger.info("kanata: ServiceProxyController started",
                                metadata: ["nodes": .stringConvertible(allGatewayVMs.count)])
            await serviceProxyController.run()
        }

        // MARK: - クラスタ単位コンポーネント: ServiceStatusReconciler + HostPortProxy

        // ServiceStatusReconciler は Service watch でクラスタ全体の LoadBalancer VIP を管理する。
        // onVIPsChanged で control-plane gateway VM への ip addr add を繋ぎ、
        // ProxyReconciler が status 変化で nft DNAT を自動追従する (連鎖設計)。
        let controlPlaneGateway: any GatewayControl = perNodeStacks.first(where: {
            $0.nodeDescriptor.role == .controlPlane
        })?.gatewayVM ?? NoopGatewayControl()

        let serviceStatusReconciler = ServiceStatusReconciler(
            serviceClient: kubeClient,
            rawRestClient: rawRestClient,
            subnet: desc.subnet,
            vipStart: desc.loadBalancerVIPStart,
            vipEnd: desc.loadBalancerVIPEnd,
            onVIPsChanged: { vips in
                // VIP 採番/解放後に control-plane gateway へ差分適用する。
                // applyVirtualIPs は GatewayVM が起動済みでなければ自然にエラー吸収される。
                try? await controlPlaneGateway.applyVirtualIPs(vips)
            },
            logger: Logger(label: "kanata.service-status-reconciler")
        )
        let serviceStatusTask = Task {
            await serviceStatusReconciler.run()
        }
        logger.info("kanata: ServiceStatusReconciler started",
                    metadata: ["subnet": .string(desc.subnet),
                               "vipStart": .stringConvertible(desc.loadBalancerVIPStart),
                               "vipEnd": .stringConvertible(desc.loadBalancerVIPEnd)])

        // HostPortProxy: 全ノードの extraPortMappings を集約し、空なら起動しない。
        let allExtraPortMappings = desc.nodes.flatMap { $0.extraPortMappings }
        let capturedPodRuntime = podRuntime
        let hostPortProxy: HostPortProxy?
        if !allExtraPortMappings.isEmpty {
            let proxy = HostPortProxy(
                mappings: allExtraPortMappings,
                serviceClient: kubeClient,
                endpointSliceClient: RawEndpointSliceClient(rawRestClient: rawRestClient),
                execRunner: podRuntime,
                findPodUID: { ip in
                    await capturedPodRuntime.findPodUIDByIP(ip)
                },
                findContainerName: { ip in
                    await capturedPodRuntime.findPodContainerNameByIP(ip)
                },
                logger: Logger(label: "kanata.hostport-proxy")
            )
            hostPortProxy = proxy
            Task {
                await proxy.start()
            }
            logger.info("kanata: HostPortProxy started",
                        metadata: ["mappings": .stringConvertible(allExtraPortMappings.count)])
        } else {
            hostPortProxy = nil
            logger.info("kanata: HostPortProxy skipped (extraPortMappings なし)")
        }

        // MARK: - per-node + 共有: TaskGroup で全コンポーネントを並行起動

        // NodeController / PodController / KubeletServer / CSRManager / StaticPodSource を
        // 全ノード分まとめて並行起動する。gateway boot は上のバックグラウンド Task に委ねる。
        let capturedPerNodeCSRMap = perNodeCSRMap
        try await withThrowingTaskGroup(of: Void.self) { group in
            // per-node スタックを全て起動する
            for stack in perNodeStacks {
                let capturedNodeController = stack.nodeController
                let capturedPodController = stack.podController
                let capturedKubeletServer = stack.kubeletServer
                let capturedSps = stack.staticPodSource

                group.addTask {
                    // N-8 対応済み: NodeController は config.kubeletPort(= nodeDesc.kubeletPort)を
                    // daemonEndpoints 広告に使い、Logger に node=<name> を付与して起動する。
                    try await capturedNodeController.start()
                }
                group.addTask {
                    // N-7 対応済み: PodController は init 時に注入された nodeNetworkContext を
                    // startPod へ渡す。Logger label も "kanata.podcontroller.<node>" で分離済み。
                    try await capturedPodController.start()
                }
                group.addTask {
                    // N-9: KubeletServer は KubeletServerConfig.port で listen する。
                    // per-node で nodeDesc.kubeletPort が設定済みのため、別ポート listen が実現される。
                    try await capturedKubeletServer.start()
                }

                // static pod ソースの FSEvents 監視ループ(ホストノードのみ有効)。
                // PodController 内の runStaticPodLoop がイベントを消費するが、
                // ソース側の run() もここで起動して manifest ディレクトリの watch を開始する。
                if let source = capturedSps, let sps = source as? StaticPodSource {
                    group.addTask {
                        await sps.run()
                    }
                }
            }

            // N-9: CSRManager は per-node で renewal ループを起動する。
            for (_, nodeCSR) in capturedPerNodeCSRMap {
                let capturedMgr = nodeCSR.manager
                group.addTask {
                    await capturedMgr.run()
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

        // graceful shutdown: クラスタ単位コンポーネントを先に停止する。
        // HostPortProxy は即時キャンセル (accept ループ終了 + 進行中 relay 閉鎖)。
        hostPortProxy?.stop()
        // ServiceStatusReconciler の Task をキャンセルして reconcile ループを終了する。
        serviceStatusTask.cancel()
        logger.info("kanata: ServiceStatusReconciler / HostPortProxy stopped")

        // graceful shutdown: 全 pod VM を停止してから終了する。
        // launchd の ExitTimeout(300s、nodePlistContent の nodeExitTimeoutSeconds 参照)内に収まるよう
        // gracePeriodSeconds=30 で停止する。pod-host 統合により 1 プロセスが多数の pod VM を抱えるが、
        // stopAllPods 内部は並列 stop のため pod 数増でも 300s 以内に収まる前提。
        // これにより vmnet network を CFRelease した後に DeleteCluster が終了できる。
        logger.info("kanata: graceful shutdown — stopping all pod VMs")
        await podRuntime.stopAllPods(gracePeriodSeconds: 30)
        logger.info("kanata: all pod VMs stopped")

        // 全ノードのコントローラを shutdown する
        for stack in perNodeStacks {
            await stack.nodeController.shutdown()
        }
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

