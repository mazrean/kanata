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
//   containers: ["gw"(nicolaka/netshoot), "coredns"(coredns/coredns:1.12.1)]
//   volumes: [VolumeSpec(name:"coredns-config", hostPath:<runDir>/gateway-coredns)]
//     coredns コンテナが /etc/coredns にマウント (virtiofs)
//   kernelPathOverride: natKernelPath (.artifacts/nat-kernel/vmlinux)
//   podIP: podSubnet の .1 (固定)
//   restartPolicy: .always (kanata kill -9 後の T4 生存性)
//
// CoreDNS 設定フロー:
//   startPod 前 → Foundation で <runDir>/gateway-coredns/{Corefile,cluster.hosts} を書く
//   virtiofs により coredns コンテナ内 /etc/coredns に同期される
//   coredns は distroless (sh なし) なので exec は不可。ホスト側書き込みのみ。
//   applyDNSZone → <runDir>/gateway-coredns/cluster.hosts を Foundation でアトミック書き込み
//   CoreDNS hosts プラグインの reload 5s が mtime 変化を自動検知して反映。
//
// nft 駆動経路: GatewayVM →(Exec RPC)→ kanata-gateway shim → gw コンテナ → VM ルート netns
//   gw コンテナは netshoot (sh/nft あり) なので exec 可能。
//
// 参照: docs/adr/0005-gateway-vm-networking.md, docs/adr/0011-gateway-vm-netns-and-control-protocol.md

import Containerization
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import KanataShimAPI
import Logging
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
    private let gatewayIP: String       // e.g. "192.168.210.1"
    private let podRuntime: PodRuntimeImpl
    /// PodRuntimeImpl が shim メタを置くディレクトリ。
    /// ensureRunning が recoverPods より先に呼ばれた場合でも
    /// ファイルベースで shim 生存確認できるようにする。
    private let runDir: String
    /// ImageStore のパス (.artifacts/images)。gw イメージの local import に使用。
    private let imagesDir: String
    private let logger: Logger

    // MARK: 定数

    private static let gwContainerID = "gw"
    private static let coreDNSContainerID = "coredns"
    private static let coreDNSVolumeName = "coredns-config"

    /// ゲートウェイ CoreDNS 設定ディレクトリ名 (<runDir>/<coreDNSConfigDirName>)。
    /// virtiofs で coredns コンテナの /etc/coredns にマウントされる。
    private static let coreDNSConfigDirName = "gateway-coredns"

    /// VM 内 coredns コンテナのマウントポイント。
    private static let coreDNSMountPath = "/etc/coredns"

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

    public init(
        natKernelPath: String,
        podSubnet: String,
        podRuntime: PodRuntimeImpl,
        runDir: String = "\(NSHomeDirectory())/.kanata/run",
        imagesDir: String = "\(NSHomeDirectory())/.kanata/.artifacts/images",
        logger: Logger
    ) {
        self.natKernelPath = natKernelPath
        self.podSubnet = podSubnet
        self.podRuntime = podRuntime
        self.runDir = runDir
        self.imagesDir = imagesDir

        let parts = podSubnet.components(separatedBy: ".")
        if parts.count == 4 {
            self.gatewayIP = "\(parts[0]).\(parts[1]).\(parts[2]).1"
        } else {
            self.gatewayIP = "192.168.210.1"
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
        if let socketPath = await podRuntime.gatewaySocketPath() {
            logger.debug("GatewayVM: gateway shim already running (via recoverPods)",
                         metadata: ["socket": .string(socketPath)])
            return
        }

        // 経路 2: recoverPods より前に ensureRunning が呼ばれた場合
        // — ファイルベースで shim 生存確認して自前 reattach する
        let socketPath = "\(runDir)/\(PodRuntimeImpl.gatewayUID).sock"
        let pidFilePath = "\(runDir)/\(PodRuntimeImpl.gatewayUID).pid"
        if let pidStr = try? String(contentsOfFile: pidFilePath, encoding: .utf8),
           let pid = Int32(pidStr.trimmingCharacters(in: .whitespacesAndNewlines)),
           kill(pid, 0) == 0 {
            // shim が生きている。PodRuntime に再登録して Exec RPC を使えるようにする。
            logger.info("GatewayVM: gateway shim alive, reattaching",
                        metadata: ["pid": "\(pid)", "socket": .string(socketPath)])
            await podRuntime.reattachGateway(
                socketPath: socketPath,
                pidFilePath: pidFilePath,
                gatewayIP: gatewayIP
            )
            return
        }

        logger.info("GatewayVM: starting gateway shim-pod",
                    metadata: ["gateway_ip": .string(gatewayIP), "kernel": .string(natKernelPath)])

        // gw イメージを ImageStore に import する (ローカル OCI Layout から)。
        // shim の CreatePod が store.get() でヒットするため network pull が不要になる。
        // OCI Layout ディレクトリが存在しない場合は警告して続行 (shim が pull を試みる)。
        let gwOCIDir = "\(imagesDir)/../\(Self.gwImageOCIDirName)"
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

        // ホスト側の CoreDNS 設定ディレクトリを startPod 前に作成し
        // Corefile と空の cluster.hosts を書き込む。
        // virtiofs 経由で coredns コンテナの /etc/coredns に同期される。
        let configDir = "\(runDir)/\(Self.coreDNSConfigDirName)"
        try prepareCoreDNSConfigDir(at: configDir)

        // .1 IP を IP プールから除外してから startPod を呼ぶ
        await podRuntime.reserveGatewayIP(gatewayIP)

        let pod = PodSpec(
            uid: PodRuntimeImpl.gatewayUID,
            namespace: "kube-system",
            name: "kanata-gateway",
            containers: [
                ContainerSpec(
                    name: Self.gwContainerID,
                    image: Self.gwImage,
                    command: Self.gwCommand
                ),
                ContainerSpec(
                    name: Self.coreDNSContainerID,
                    image: "docker.io/coredns/coredns:1.12.1",
                    // distroless イメージのため sh は存在しない。
                    // Corefile は virtiofs マウントで起動時に /etc/coredns/Corefile として存在する。
                    command: ["/coredns", "-conf", "\(Self.coreDNSMountPath)/Corefile"],
                    volumeMounts: [
                        ContainerVolumeMount(
                            volumeName: Self.coreDNSVolumeName,
                            mountPath: Self.coreDNSMountPath
                        ),
                    ]
                ),
            ],
            volumes: [
                VolumeSpec(name: Self.coreDNSVolumeName, hostPath: configDir),
            ],
            cpus: 1,
            memoryBytes: 256 * 1024 * 1024,
            podIP: gatewayIP,
            restartPolicy: .always,
            dnsPolicy: .none,
            dnsConfig: .empty,
            kernelPathOverride: natKernelPath
        )

        _ = try await podRuntime.startPod(pod: pod)
        logger.info("GatewayVM: gateway shim-pod started")

        // 初期セットアップ: ip_forward / send_redirects
        // CoreDNS は virtiofs マウント済み Corefile で自律起動するため exec 不要
        try await setupGateway()
    }

    public func applyNftRuleset(_ ruleset: String) async throws {
        guard let socketPath = await podRuntime.gatewaySocketPath() else {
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
        // coredns は distroless のため exec 不可。ホスト側ファイルを Foundation でアトミック書き換え。
        // virtiofs 経由でゲスト側に伝播し、CoreDNS hosts プラグインの reload 5s が mtime 変化を検知する。
        let configDir = "\(runDir)/\(Self.coreDNSConfigDirName)"
        let hostsPath = "\(configDir)/cluster.hosts"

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

    // MARK: - Private: 初期セットアップ

    /// ゲートウェイ shim 起動直後に ip_forward / send_redirects を設定する。
    /// CoreDNS は virtiofs マウント済み Corefile で自律起動するため exec による初期化は不要。
    ///
    /// gw コンテナ (alpine) は起動後に apk add で nft/nc をインストールするため、
    /// ツールが利用可能になるまで最大 60s (2s×30) リトライする。
    private func setupGateway() async throws {
        guard let socketPath = await podRuntime.gatewaySocketPath() else {
            throw GatewayVMError.notRunning
        }

        // apk add が完了するまで nft が存在しない。
        // "nft list ruleset" が成功するまでリトライして tooling 準備完了を確認する。
        logger.info("GatewayVM: waiting for gw container tools (apk add in progress)")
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

        // CoreDNS が :53 を listen するまで待つ (最大 10 秒)
        // gw コンテナ (alpine + netcat-openbsd) 経由で nc -zu を使う。
        // coredns は distroless なので nc 不可。
        var dnsReady = false
        for _ in 0..<20 {
            try await Task.sleep(nanoseconds: 500_000_000)
            let checkResult = try? await execInGW(
                socketPath: socketPath,
                args: ["sh", "-c", "nc -zu 127.0.0.1 53 && echo ok"]
            )
            if checkResult?.exitCode == 0 {
                dnsReady = true
                break
            }
        }
        if dnsReady {
            logger.info("GatewayVM: CoreDNS ready on :53")
        } else {
            logger.warning("GatewayVM: CoreDNS may not be ready yet, continuing anyway")
        }
    }

    /// ホスト側の CoreDNS 設定ディレクトリを作成し、Corefile と空の cluster.hosts を書く。
    /// startPod より前に呼ぶこと (virtiofs はマウント時のディレクトリスナップショットを使うため)。
    private func prepareCoreDNSConfigDir(at configDir: String) throws {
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

        logger.debug("GatewayVM: CoreDNS config dir prepared", metadata: ["dir": .string(configDir)])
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
        try await withGRPCClient(
            transport: .http2NIOPosix(
                target: .unixDomainSocket(path: socketPath),
                transportSecurity: .plaintext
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
