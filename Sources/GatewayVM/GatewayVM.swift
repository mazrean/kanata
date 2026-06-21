// GatewayVM — ゲートウェイ VM の管理 actor
//
// 責務:
//   - NAT カーネル (.artifacts/nat-kernel/vmlinux) でゲートウェイ擬似 Pod を起動する
//   - 寿命管理は kanata-pod-shim に委譲する (D1=シム管理)。kanata kill -9 後も shim は生存し、
//     kanata 再起動後は既存 shim に再接続する (PodRuntimeImpl.recoverPods 経由)。
//   - nft ルールセット / DNS ゾーンを shim の Exec RPC 経由で gw コンテナに適用する。
//
// G1a 確定: LinuxContainer は network namespace を独立させない (LinuxContainer.swift:416
//   の namespaces リストに .network がない)。各コンテナは VM のルート netns を共有する。
//   → Exec RPC で実行した nft/sysctl は VM ルート netns に直接作用する。
//
// ゲートウェイ擬似 Pod の構成:
//   uid: "kanata-gateway" (PodRuntimeImpl.gatewayUID)
//   containers: ["gw"(kanata/gateway:latest)]
//   kernelPathOverride: natKernelPath (.artifacts/nat-kernel/vmlinux)
//   podIP: podSubnet の .1 (固定)
//   restartPolicy: .always (kanata kill -9 後の T4 生存性)
//
// CoreDNS は ADR-0016 により CP static pod (podSubnet.4) へ移設済み。
//   applyDNSZone → <runDir>/coredns/cluster.hosts を Foundation でアトミック書き込み
//   virtiofs により CoreDNS static pod VM 内 /etc/coredns に同期される
//   CoreDNS hosts プラグインの reload 5s が mtime 変化を自動検知して反映。
//
// nft 駆動経路: GatewayVM →(Exec RPC)→ kanata-gateway shim → gw コンテナ → VM ルート netns
//   gw コンテナは sh/nft 焼込みイメージなので exec 可能。
//
// 参照: docs/adr/0005-gateway-vm-networking.md, docs/adr/0011-gateway-vm-netns-and-control-protocol.md
//         docs/adr/0016-coredns-static-pod.md

import Containerization
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import KanataShimAPI
import Logging
import NIOCore
import PodRuntime

// MARK: - GatewayControl プロトコル

/// GatewayVM が実装するコントロール面 API。
/// G2 以降の ProxyReconciler / DNS コンポーネントが利用する。
public protocol GatewayControl: Sendable {
    /// ゲートウェイ VM が稼働していることを保証する。未起動なら起動し、起動済みなら何もしない。
    /// kanata 再起動後の recover パスでも呼ぶ。
    func ensureRunning() async throws

    /// nft ルールセット全体を原子的に差し替える。
    /// `ruleset` は `nft -f -` に渡せる形式の文字列 (ProxyReconciler が生成するアトミック自己完結形式)。
    func applyNftRuleset(_ ruleset: String) async throws

    /// DNS ゾーン設定を CoreDNS hosts ファイルに適用する。
    /// `zoneData` は hosts ファイル形式 (IP FQDN の行リスト)。
    func applyDNSZone(_ zoneData: String) async throws

    /// LoadBalancer VIP を gateway VM の NIC に宣言的・冪等に付与する。
    /// `vips` が現在付与済みセットと同一なら no-op に収束する。
    /// 追加分は `ip addr add <VIP>/32 dev eth0`、削除分は `ip addr del <VIP>/32 dev eth0` で適用する。
    func applyVirtualIPs(_ vips: [String]) async throws
}

// MARK: - NoopGatewayControl

/// GatewayControl の何もしない実装。gateway が0件のときのフォールバック用。
public struct NoopGatewayControl: GatewayControl, Sendable {
    public init() {}
    public func ensureRunning() async throws {}
    public func applyNftRuleset(_ ruleset: String) async throws {}
    public func applyDNSZone(_ zoneData: String) async throws {}
    public func applyVirtualIPs(_ vips: [String]) async throws {}
}

// MARK: - GatewayVMError

public enum GatewayVMError: Error, CustomStringConvertible {
    case bootFailed(String)
    case execFailed(command: String, exitCode: Int32, stderr: String)
    case notRunning

    public var description: String {
        switch self {
        case .bootFailed(let reason):
            return "GatewayVM boot failed: \(reason)"
        case .execFailed(let cmd, let code, let stderr):
            return "GatewayVM exec '\(cmd)' failed (exit=\(code)): \(stderr.prefix(200))"
        case .notRunning:
            return "GatewayVM is not running"
        }
    }
}

// MARK: - GatewayVM actor

@available(macOS 26.0, *)
public actor GatewayVM: GatewayControl {

    // MARK: 設定

    private let natKernelPath: String
    private let podSubnet: String       // e.g. "192.168.210.0"
    /// このノードの gateway VM UID。ADR-0023 D-5: "kanata-gateway-<nodeName>"。
    /// シングルノード後方互換では PodRuntimeImpl.gatewayUID ("kanata-gateway") を渡す。
    private let nodeUID: String
    /// このノードの gateway VM IP (podSubnet の .5/.6/.7…)。
    /// ADR-0023 D-3: nodeIndex=0→.5, 1→.6, 2→.7。呼び出し元が ClusterPaths.gatewayIP で算出して渡す。
    private let gatewayIP: String       // e.g. "192.168.210.5"
    private let podRuntime: PodRuntimeImpl
    /// PodRuntimeImpl が shim メタを置くディレクトリ。
    /// ensureRunning が recoverPods より先に呼ばれた場合でも
    /// ファイルベースで shim 生存確認できるようにする。
    private let runDir: String
    /// CoreDNS static pod 設定ディレクトリのホスト側パス。
    /// applyDNSZone の cluster.hosts 書き込み先と CoreDNS Pod の virtiofs hostPath が一致する必要がある。
    /// --cp-dns-config-dir で上書きされた場合は KanataCommand が非デフォルト値を注入する (ADR-0016)。
    private let coreDNSConfigDir: String
    /// ImageStore のパス (.artifacts/images)。gw イメージの local import に使用。
    private let imagesDir: String
    /// gw-image OCI Layout ディレクトリ (read-only バンドル資産)。
    /// 空の場合は後方互換で `<imagesDir>/../gw-image` を使う。
    private let gwImageDir: String
    private let logger: Logger

    // MARK: 実行時状態

    /// 現在 gateway VM の NIC に付与済みの VIP セット。
    /// applyVirtualIPs が差分適用するために保持する。actor 内なので排他アクセスが保証される。
    private var appliedVIPs: Set<String> = []

    // MARK: 定数

    private static let gwContainerID = "gw"

    /// setupGateway の send_redirects 無効化ループと同じ NIC 名 "eth0" を使用する。
    /// gateway VM は vmnet に接続された単一 NIC で起動し、
    /// sysctl の iface ループ (line 368) が "eth0" を明示しているためここも固定とする。
    private static let gwNICName = "eth0"

    /// gw コンテナイメージ参照名 (G8: alpine ベースの nft 焼込みイメージ)。
    /// Makefile の build-gw-image が .artifacts/gw-image/ に OCI Layout として export し、
    /// ensureRunning が store.load() で ImageStore に import する。
    /// 参照名は Dockerfile の --tag と一致させる。
    private static let gwImage = "docker.io/kanata/gateway:latest"

    /// gw コンテナ起動コマンド。
    /// nft/iproute2/netcat-openbsd はイメージに焼込み済みのため apk add 不要。
    private static let gwCommand: [String] = ["sleep", "infinity"]

    /// nft ツールが利用可能になるまで待つ最大試行回数 (2s×5 = 10s)。
    /// イメージに焼込み済みなので短い safety マージンで十分。
    private static let nftReadyMaxRetries = 5

    /// gw イメージの OCI Layout ディレクトリ名 (<artifactsDir>/<gwImageOCIDirName>)。
    /// Makefile の build-gw-image ターゲットがここに出力する。
    private static let gwImageOCIDirName = "gw-image"

    // MARK: - init

    /// - Parameters:
    ///   - natKernelPath: NAT カーネルバイナリパス (.artifacts/nat-kernel/vmlinux)。
    ///   - podSubnet: VM ネットワーク CIDR ベース (e.g. "192.168.210.0")。
    ///   - nodeUID: このノードの gateway VM UID。ADR-0023 D-5: "kanata-gateway-<nodeName>"。
    ///     省略時はシングルノード後方互換値 PodRuntimeImpl.gatewayUID ("kanata-gateway") を使う。
    ///   - gatewayIP: このノードの gateway VM IP。ADR-0023 D-3 に従い ClusterPaths.gatewayIP
    ///     で算出した値 (nodeIndex=0→.5, 1→.6, …) を渡す。省略時は podSubnet から .5 を導出する。
    ///   - podRuntime: Pod 起動・shim 管理を担う PodRuntimeImpl インスタンス。
    ///   - runDir: shim ソケット等の実行時ファイルを置くディレクトリ。
    ///   - coreDNSConfigDir: CoreDNS hosts ファイルの書き込み先ディレクトリ。空の場合は runDir/coredns。
    ///   - imagesDir: ImageStore ディレクトリ (.artifacts/images)。
    ///   - gwImageDir: gw-image OCI Layout ディレクトリ。空の場合は <imagesDir>/../gw-image。
    ///   - logger: ロガー。
    public init(
        natKernelPath: String,
        podSubnet: String,
        nodeUID: String = PodRuntimeImpl.gatewayUID,
        gatewayIP: String = "",
        podRuntime: PodRuntimeImpl,
        runDir: String = "\(NSHomeDirectory())/.kanata/run",
        coreDNSConfigDir: String = "",
        imagesDir: String = "\(NSHomeDirectory())/.kanata/.artifacts/images",
        gwImageDir: String = "",
        logger: Logger
    ) {
        self.natKernelPath = natKernelPath
        self.podSubnet = podSubnet
        self.nodeUID = nodeUID
        self.podRuntime = podRuntime
        self.runDir = runDir
        // coreDNSConfigDir が空の場合は runDir 確定後に既定値 (<runDir>/coredns) を組み立てる。
        // --cp-dns-config-dir で上書きされた場合はその値をそのまま使う。
        self.coreDNSConfigDir = coreDNSConfigDir.isEmpty ? "\(runDir)/coredns" : coreDNSConfigDir
        self.imagesDir = imagesDir
        self.gwImageDir = gwImageDir

        // gatewayIP が明示されなかった場合は podSubnet から .5 を導出する(後方互換)。
        // マルチノード利用時は ClusterPaths.gatewayIP で算出した値を明示的に渡すこと。
        // .1=host bridge, .2=apiserver, .3=etcd, .4=coreDNS, .5=gateway VM (nodeIndex=0)
        if !gatewayIP.isEmpty {
            self.gatewayIP = gatewayIP
        } else {
            let parts = podSubnet.components(separatedBy: ".")
            self.gatewayIP = parts.count == 4 ? "\(parts[0]).\(parts[1]).\(parts[2]).5" : "192.168.210.5"
        }

        self.logger = logger
    }

    // MARK: - GatewayControl

    public func ensureRunning() async throws {
        // NAT カーネルが存在しない場合はゲートウェイを起動しない。
        // ClusterIP / DNS は未対応になるが Pod 自体は動作し続ける。
        guard FileManager.default.fileExists(atPath: natKernelPath) else {
            logger.warning("GatewayVM: NAT kernel not found, skipping gateway boot",
                           metadata: ["path": .string(natKernelPath)])
            return
        }

        // 経路 1: recoverPods が先に完了した場合 — runningShims に entry が入っている
        // registerGatewayUID は idempotent なので recover 前後どちらで呼んでも安全。
        await podRuntime.registerGatewayUID(nodeUID)
        if let socketPath = await podRuntime.gatewaySocketPath(uid: nodeUID) {
            logger.debug("GatewayVM: gateway shim already running (via recoverPods)",
                         metadata: ["uid": .string(nodeUID), "socket": .string(socketPath)])
            return
        }

        logger.info("GatewayVM: starting gateway shim-pod",
                    metadata: ["uid": .string(nodeUID), "ip": .string(gatewayIP), "kernel": .string(natKernelPath)])

        // gw イメージを ImageStore に import する (ローカル OCI Layout から)。
        // shim の CreatePod が store.get() でヒットするため network pull が不要になる。
        // OCI Layout ディレクトリが存在しない場合は警告して続行 (shim が pull を試みる)。
        // gwImageDir が解決済み(brew/dev)ならそれを使い、空なら後方互換で <imagesDir>/../gw-image を導出する。
        let gwOCIDir = gwImageDir.isEmpty ? "\(imagesDir)/../\(Self.gwImageOCIDirName)" : gwImageDir
        let gwOCIURL = URL(fileURLWithPath: gwOCIDir).standardized
        if FileManager.default.fileExists(atPath: gwOCIURL.path) {
            do {
                let store = try ImageStore(path: URL(fileURLWithPath: imagesDir))
                let loaded = try await store.load(from: gwOCIURL)
                logger.info("GatewayVM: gw image loaded from local OCI layout",
                            metadata: ["ref": .string(loaded.first?.reference ?? "?"), "dir": .string(gwOCIURL.path)])
            } catch {
                logger.warning("GatewayVM: failed to load gw image from OCI layout, shim will pull",
                               metadata: ["error": .string(error.localizedDescription)])
            }
        } else {
            logger.warning("GatewayVM: gw OCI layout not found, shim will pull from registry",
                           metadata: ["dir": .string(gwOCIURL.path)])
        }

        // .1 IP を IP プールから除外してから startPod を呼ぶ
        await podRuntime.reserveGatewayIP(gatewayIP)

        // CoreDNS は ADR-0016 により CP static pod (podSubnet.4) へ移設済み。
        // gw コンテナ (nft) のみを含むシンプルな Pod spec。
        // uid/name は nodeUID (= "kanata-gateway-<nodeName>") を使い、N ノードで衝突しない。
        let pod = PodSpec(
            uid: nodeUID,
            namespace: "kube-system",
            name: nodeUID,
            containers: [
                ContainerSpec(
                    name: Self.gwContainerID,
                    image: Self.gwImage,
                    command: Self.gwCommand
                ),
            ],
            volumes: [],
            cpus: 1,
            memoryBytes: 256 * 1024 * 1024,
            podIP: gatewayIP,
            restartPolicy: .always,
            dnsPolicy: .none,
            dnsConfig: .empty,
            kernelPathOverride: natKernelPath
        )

        // N-4: NodeNetworkContext を渡す。gateway pod は bootInProcess で isGatewayPod=true になり
        // actualGateway(.1) を使うため gatewayIP の値は routing に影響しない。
        let nodeContext = NodeNetworkContext(gatewayIP: gatewayIP, gatewayUID: nodeUID)
        _ = try await podRuntime.startPod(pod: pod, nodeContext: nodeContext)
        logger.info("GatewayVM: gateway shim-pod started")

        // 初期セットアップ: ip_forward / send_redirects
        // CoreDNS は virtiofs マウント済み Corefile で自律起動するため exec 不要
        try await setupGateway()
    }

    public func applyNftRuleset(_ ruleset: String) async throws {
        guard let socketPath = await podRuntime.gatewaySocketPath(uid: nodeUID) else {
            throw GatewayVMError.notRunning
        }
        logger.info("GatewayVM: applying nft ruleset")
        // ProxyReconciler が生成するアトミック自己完結ルールセットをそのまま nft -f - に流す
        let result = try await execInGW(
            socketPath: socketPath,
            args: ["sh", "-c", "printf '%s' \(shellQuote(ruleset)) | /usr/sbin/nft -f -"]
        )
        if result.exitCode != 0 {
            logger.error("GatewayVM: nft -f failed",
                         metadata: ["exit": "\(result.exitCode)", "stderr": .string(result.stderr.prefix(300).description)])
            throw GatewayVMError.execFailed(
                command: "nft -f -",
                exitCode: result.exitCode,
                stderr: result.stderr
            )
        }
        logger.info("GatewayVM: nft ruleset applied")
    }

    public func applyDNSZone(_ zoneData: String) async throws {
        // CoreDNS は distroless のため exec 不可。ホスト側ファイルを Foundation でアトミック書き換え。
        // virtiofs 経由で CoreDNS static pod VM 内 /etc/coredns/cluster.hosts に伝播し、
        // CoreDNS hosts プラグインの reload 5s が mtime 変化を自動検知して反映する。
        // 書き込み先は init 時に確定した coreDNSConfigDir (ADR-0016)。
        // --cp-dns-config-dir で上書きされた場合も KanataCommand が注入した値を使うため一致が保証される。
        let hostsPath = "\(coreDNSConfigDir)/cluster.hosts"

        logger.info("GatewayVM: applying DNS zone (host-side write)", metadata: ["len": "\(zoneData.count)"])

        guard let data = zoneData.data(using: .utf8) else {
            throw GatewayVMError.bootFailed("applyDNSZone: zoneData is not valid UTF-8")
        }
        do {
            // Data.write(options:.atomic) は内部で tmp→rename するため既存ファイルを上書きできる。
            // FileManager.moveItem は dest 存在時に throw するので使わない。
            try data.write(to: URL(fileURLWithPath: hostsPath), options: .atomic)
        } catch {
            // アトミック write が失敗した場合は直書き fallback しない(半端な状態を避ける)
            logger.warning("GatewayVM: failed to write CoreDNS hosts file",
                           metadata: ["error": .string(error.localizedDescription)])
            throw error
        }

        let recordCount = zoneData.isEmpty ? 0 : zoneData.components(separatedBy: "\n").filter { !$0.isEmpty }.count
        logger.info("GatewayVM: CoreDNS hosts file updated", metadata: ["records": "\(recordCount)"])
    }

    public func applyVirtualIPs(_ vips: [String]) async throws {
        // nodeIndex=0 の gateway VM のみが VIP を集約して保持する (L2 ARP 競合回避)。
        // nft DNAT による fan-out は別担当が全 gateway に設定する。
        guard let socketPath = await podRuntime.gatewaySocketPath(uid: nodeUID) else {
            throw GatewayVMError.notRunning
        }

        let desired = Set(vips)

        // 同一セットなら何もしない — applyNftRuleset の冪等スキップと同じ思想。
        guard desired != appliedVIPs else {
            logger.debug("GatewayVM: VIPs unchanged, skipping apply", metadata: ["count": "\(desired.count)"])
            return
        }

        let toAdd    = desired.subtracting(appliedVIPs)
        let toRemove = appliedVIPs.subtracting(desired)

        logger.info("GatewayVM: applying VIP diff",
                    metadata: ["add": "\(toAdd.count)", "del": "\(toRemove.count)", "nic": .string(Self.gwNICName)])

        // 削除を先に実行して IP の重複付与を避ける。
        for vip in toRemove.sorted() {
            logger.debug("GatewayVM: removing VIP", metadata: ["vip": .string(vip)])
            let result = try await execInGW(
                socketPath: socketPath,
                args: ["ip", "addr", "del", "\(vip)/32", "dev", Self.gwNICName]
            )
            if result.exitCode != 0 {
                // EADDRNOTAVAIL (アドレス未存在) は実質 no-op なので警告どまり。
                // 他エラーは throw して呼び出し元に伝える。
                logger.warning("GatewayVM: ip addr del failed",
                               metadata: ["vip": .string(vip), "exit": "\(result.exitCode)",
                                          "stderr": .string(result.stderr.prefix(200).description)])
                throw GatewayVMError.execFailed(
                    command: "ip addr del \(vip)/32 dev \(Self.gwNICName)",
                    exitCode: result.exitCode,
                    stderr: result.stderr
                )
            }
        }

        // 追加。
        for vip in toAdd.sorted() {
            logger.debug("GatewayVM: adding VIP", metadata: ["vip": .string(vip)])
            let result = try await execInGW(
                socketPath: socketPath,
                args: ["ip", "addr", "add", "\(vip)/32", "dev", Self.gwNICName]
            )
            if result.exitCode != 0 {
                logger.error("GatewayVM: ip addr add failed",
                             metadata: ["vip": .string(vip), "exit": "\(result.exitCode)",
                                        "stderr": .string(result.stderr.prefix(200).description)])
                throw GatewayVMError.execFailed(
                    command: "ip addr add \(vip)/32 dev \(Self.gwNICName)",
                    exitCode: result.exitCode,
                    stderr: result.stderr
                )
            }
        }

        // 内部状態を更新して次回呼び出しの差分計算に使う。
        appliedVIPs = desired
        logger.info("GatewayVM: VIPs applied",
                    metadata: ["active": "\(appliedVIPs.count)", "nic": .string(Self.gwNICName)])
    }

    // MARK: - Private: 初期セットアップ

    /// ゲートウェイ shim 起動直後に ip_forward / send_redirects を設定する。
    ///
    /// gw コンテナ (nft 焼込みイメージ) は起動後すぐにツールが利用可能になるが、
    /// 念のため "nft list ruleset" が成功するまで最大 10s (2s×5) リトライする。
    /// CoreDNS は ADR-0016 により CP static pod へ移設済みのため、:53 待ちは不要。
    private func setupGateway() async throws {
        guard let socketPath = await podRuntime.gatewaySocketPath(uid: nodeUID) else {
            throw GatewayVMError.notRunning
        }

        // nft が利用可能になるまでリトライして tooling 準備完了を確認する。
        logger.info("GatewayVM: waiting for gw container tools")
        var toolsReady = false
        for attempt in 0..<Self.nftReadyMaxRetries {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            let result = try? await execInGW(socketPath: socketPath, args: ["nft", "list", "ruleset"])
            if result?.exitCode == 0 {
                toolsReady = true
                logger.info("GatewayVM: gw container tools ready",
                            metadata: ["attempt": "\(attempt + 1)"])
                break
            }
        }
        guard toolsReady else {
            throw GatewayVMError.bootFailed("gw container tools (nft) not ready after \(Self.nftReadyMaxRetries * 2)s")
        }

        // ip_forward を有効化
        logger.info("GatewayVM: enabling ip_forward")
        let ipfResult = try await execInGW(
            socketPath: socketPath,
            args: ["sysctl", "-w", "net.ipv4.ip_forward=1"]
        )
        guard ipfResult.exitCode == 0 else {
            throw GatewayVMError.execFailed(
                command: "sysctl ip_forward=1",
                exitCode: ipfResult.exitCode,
                stderr: ipfResult.stderr
            )
        }
        logger.info("GatewayVM: ip_forward enabled")

        // ICMP redirect を無効化
        for iface in ["all", "default", "eth0"] {
            _ = try? await execInGW(
                socketPath: socketPath,
                args: ["sysctl", "-w", "net.ipv4.conf.\(iface).send_redirects=0"]
            )
        }
    }

    // MARK: - Private: Exec RPC ヘルパ

    struct ExecResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    /// gw コンテナ (netshoot) に Exec RPC を送る。nft/sysctl/ip コマンド用。
    private func execInGW(socketPath: String, args: [String]) async throws -> ExecResult {
        try await execViaShim(socketPath: socketPath, containerID: Self.gwContainerID, args: args)
    }

    /// shim の Exec RPC (bidi streaming) を呼び出してコマンドを実行し、終了コードと出力を返す。
    private func execViaShim(socketPath: String, containerID: String, args: [String]) async throws -> ExecResult {
        // M23 CP 収束修正: loopback exec も singleton ELG を奪わないよう
        // PodRuntime の loopback 専用 ELG に載せる (in-process のとき)。
        let elg = await podRuntime.loopbackEventLoopGroup()
        return try await withGRPCClient(
            transport: .http2NIOPosix(
                target: .unixDomainSocket(path: socketPath),
                transportSecurity: .plaintext,
                eventLoopGroup: elg
            )
        ) { grpcClient in
            let client = PodShim.Client(wrapping: grpcClient)

            let setupMsg: ShimV1_ExecClientMessage = {
                var setup = ShimV1_ExecSetup()
                setup.containerID = containerID
                setup.processID = UUID().uuidString
                setup.command = args
                setup.env = ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"]
                setup.tty = false
                var msg = ShimV1_ExecClientMessage()
                msg.setup = setup
                return msg
            }()
            let closeMsg: ShimV1_ExecClientMessage = {
                var msg = ShimV1_ExecClientMessage()
                msg.stdinClose = true
                return msg
            }()

            let req = GRPCCore.StreamingClientRequest(of: ShimV1_ExecClientMessage.self) { writer in
                try await writer.write(setupMsg)
                try await writer.write(closeMsg)
            }

            return try await client.exec(request: req) { response in
                var stdoutData = Data()
                var stderrData = Data()
                var exitCode: Int32 = -1

                for try await msg in response.messages {
                    switch msg.payload {
                    case .stdoutChunk(let data):
                        stdoutData.append(data)
                    case .stderrChunk(let data):
                        stderrData.append(data)
                    case .exitCode(let code):
                        exitCode = code
                    case .none:
                        break
                    }
                }

                return ExecResult(
                    exitCode: exitCode,
                    stdout: String(data: stdoutData, encoding: .utf8) ?? "",
                    stderr: String(data: stderrData, encoding: .utf8) ?? ""
                )
            }
        }
    }

    // MARK: - Private: ユーティリティ

    private func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
