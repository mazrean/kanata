import Foundation
import Logging

// MARK: - ContainerRuntimeStatus

/// 1 コンテナの実行状態。PodController が NodeStatus PUT に使う。
public struct ContainerRuntimeStatus: Sendable {
    public let name: String
    public let ready: Bool
    public let restartCount: Int32
    public let image: String
    public let imageID: String
    public let containerID: String
    public let startedAt: Date?
    /// 前インスタンスの終了 exit code (再起動時のみ non-nil)。K8s lastState.terminated.exitCode に対応。
    public let lastExitCode: Int32?
    /// 前インスタンスの終了時刻 (再起動時のみ non-nil)。K8s lastState.terminated.finishedAt に対応。
    public let lastFinishedAt: Date?

    public init(
        name: String,
        ready: Bool,
        restartCount: Int32 = 0,
        image: String,
        imageID: String,
        containerID: String,
        startedAt: Date? = nil,
        lastExitCode: Int32? = nil,
        lastFinishedAt: Date? = nil
    ) {
        self.name = name
        self.ready = ready
        self.restartCount = restartCount
        self.image = image
        self.imageID = imageID
        self.containerID = containerID
        self.startedAt = startedAt
        self.lastExitCode = lastExitCode
        self.lastFinishedAt = lastFinishedAt
    }
}

// MARK: - PodRuntimeStatus

/// Pod 1 件の実行状態。PodController が Pod status PUT に使う。
public struct PodRuntimeStatus: Sendable {
    public let podUID: String
    /// K8s PodPhase: "Pending" / "Running" / "Succeeded" / "Failed"
    public let phase: String
    /// Pod に割り当てられた IP(vmnet サブネット内。Running になるまで nil)
    public let podIP: String?
    /// 通常コンテナ(spec.containers)のステータス → K8s containerStatuses に対応
    public let containerStatuses: [ContainerRuntimeStatus]
    /// init コンテナ(spec.initContainers)のステータス → K8s initContainerStatuses に対応
    public let initContainerStatuses: [ContainerRuntimeStatus]
    public let startTime: Date?

    public init(
        podUID: String,
        phase: String,
        podIP: String? = nil,
        containerStatuses: [ContainerRuntimeStatus] = [],
        initContainerStatuses: [ContainerRuntimeStatus] = [],
        startTime: Date? = nil
    ) {
        self.podUID = podUID
        self.phase = phase
        self.podIP = podIP
        self.containerStatuses = containerStatuses
        self.initContainerStatuses = initContainerStatuses
        self.startTime = startTime
    }
}

// MARK: - PodRuntimeError

public enum PodRuntimeError: Error, CustomStringConvertible {
    case podNotFound(uid: String)
    case shimLaunchFailed(uid: String, reason: String)
    case imagePullFailed(image: String, reason: String)
    case ipAllocationFailed(uid: String)

    public var description: String {
        switch self {
        case .podNotFound(let uid):
            return "Pod not found in runtime: \(uid)"
        case .shimLaunchFailed(let uid, let reason):
            return "Shim launch failed for \(uid): \(reason)"
        case .imagePullFailed(let image, let reason):
            return "Image pull failed for \(image): \(reason)"
        case .ipAllocationFailed(let uid):
            return "IP allocation failed for \(uid)"
        }
    }
}

// MARK: - NodeNetworkContext

/// startPod に渡すノードネットワーク文脈。
///
/// PodController-i が自ノードの NodeDescriptor から生成して渡す。
/// PodSpec 自体には混入させない(K8s オブジェクト対応のデータ型にインフラ文脈を持ち込まない)。
public struct NodeNetworkContext: Sendable {
    /// このノードの gateway VM の IP (例: "192.168.200.5", "192.168.200.6", ...)。
    /// pod VM の NATNetworkInterface.ipv4Gateway に設定される(ゲスト Linux の default route になる)。
    /// gateway VM 自身の起動には使わない — gateway VM は owner.actualGateway (.1) を使う。
    public let gatewayIP: String

    /// gateway VM の shim socket に使われる UID (例: "kanata-gateway-host", "kanata-gateway-worker1")。
    /// PodRuntimeImpl.gatewaySocketPath(uid:) の引数として使う。
    public let gatewayUID: String

    /// true のとき、pod は gateway VM IP の代わりに vmnet host bridge (.1) を NATNetworkInterface.ipv4Gateway に使う。
    /// CP 静的 Pod (apiserver/etcd/coredns 等) に使用。
    /// これにより vmnet DHCP がその pod の MAC→IP を正しく登録し、
    /// ホスト側から ARP/TCP でアクセスできるようになる(APIServerProxy 等)。
    public let useHostGateway: Bool

    public init(gatewayIP: String, gatewayUID: String, useHostGateway: Bool = false) {
        self.gatewayIP = gatewayIP
        self.gatewayUID = gatewayUID
        self.useHostGateway = useHostGateway
    }
}

// MARK: - PodRuntime protocol

/// Pod の VM ライフサイクルを管理するプロトコル。
///
/// 責務:
/// - `startPod`: イメージ pull → shim プロセス起動 → IP 取得 → Running 状態を返す
/// - `stopPod`: graceful 削除(SIGTERM → grace period → SIGKILL)
/// - `getPodStatus`: 現在の実行状態を返す(shim との UDS gRPC 通信)
/// - `recoverPods`: kanata 再起動後に pidfile/run-dir を読んで生存 shim を再接続
///
/// 実装: `PodRuntime` actor(`Sources/PodRuntime/PodRuntimeImpl.swift`)。
/// テスト用: `FakePodRuntime`(`Sources/PodRuntime/PodRuntime+Testing.swift`)。
public protocol PodRuntime: Sendable {
    /// Pod を起動する。完了時点で phase が Running かエラー。
    ///
    /// `pod.podIP` が空文字の場合はランタイム内部で IP を割り当てる。
    /// `pod.podIP` が非空の場合はその IP を使う(PodController が Resolver 呼び出し前に
    /// IP を確保して `PodSpec.withPodIP(_:)` で注入した場合)。
    ///
    /// `nodeContext` に自ノードの gateway IP / gateway UID を渡す(N-4)。
    /// gateway VM 自身の起動(uid がゲートウェイ UID と一致する場合)は PodRuntimeImpl 内で
    /// nodeContext.gatewayIP を使わず owner.actualGateway (.1) を使う。
    func startPod(pod: PodSpec, nodeContext: NodeNetworkContext) async throws -> PodRuntimeStatus

    /// Pod を停止する。`gracePeriod` 経過後に強制終了する。
    func stopPod(uid: String, gracePeriod: Duration) async throws

    /// 指定 UID の Pod の現在状態を返す。shim が見つからなければ nil。
    func getPodStatus(uid: String) async throws -> PodRuntimeStatus?

    /// kanata 再起動後に実行中の shim を再接続して状態を復元する。
    func recoverPods() async throws -> [PodRuntimeStatus]

    /// IP プールから Pod IP を事前確保する。
    /// PodController が Resolver に podIP を渡すために IP 割当を先に実施する。
    /// 失敗時は `PodRuntimeError.ipAllocationFailed` を throw する。
    func allocatePodIP(uid: String) async throws -> String

    /// 事前確保した IP を解放する。startPod 失敗時のロールバックに使う。
    func releasePodIP(ip: String) async

    /// 固定 IP を IP プールに予約する。static pod など外部で IP が決まっている場合に使う。
    /// 重複割当を防ぐために allocatedIPs に登録するだけで、採番は行わない。
    /// GatewayVM の reserveGatewayIP と同じ役割。
    func reservePodIP(_ ip: String) async

    /// shim が exit (自然終了/Succeeded/Failed) したときに呼ばれる callback を登録する。
    /// uid のみ渡す。PodController はこれを受けて getPod → reconcilePod を実行し
    /// phase を Succeeded/Failed に遷移させる。
    func setExitCallback(_ callback: @escaping @Sendable (String) async -> Void) async

    /// 管理下の全 Pod VM を graceful に停止する。
    ///
    /// run-node の graceful shutdown (SIGTERM 受信) 時に呼ぶ。
    /// 各 Pod に StopPod RPC → grace 待機 → SIGTERM の順で停止する。
    /// vmnet リークを防ぐため SIGKILL は使わない。
    /// 全 Pod の停止が完了するか `timeout` 秒が経過するまで待機する。
    func stopAllPods(gracePeriodSeconds: UInt32) async
}

// MARK: - VolumeSpec

/// Pod レベルのボリューム実体定義。
/// PodController(Resolver) が生成し、PodRuntime が shim の CreatePod RPC に渡す。
/// shim 側は hostPath + virtiofs share tag として使用する。
public struct VolumeSpec: Sendable {
    /// ボリューム名 (K8s volume.name)。ContainerVolumeMount.volumeName と対応。
    public let name: String
    /// ホスト側の実体化済みパス (e.g. ~/.kanata/run/pods/<uid>/volumes/<name>)
    public let hostPath: String
    /// true のときゲスト側からの書き込みを禁止する (per-share ro)
    public let readOnly: Bool

    public init(name: String, hostPath: String, readOnly: Bool = false) {
        self.name = name
        self.hostPath = hostPath
        self.readOnly = readOnly
    }
}

// MARK: - ContainerVolumeMount

/// コンテナ別のボリュームマウントポイント指定。
/// ContainerSpec.volumeMounts に含まれ、Pod の VolumeSpec.name を参照する。
public struct ContainerVolumeMount: Sendable {
    public let volumeName: String
    public let mountPath: String
    public let readOnly: Bool

    public init(volumeName: String, mountPath: String, readOnly: Bool = false) {
        self.volumeName = volumeName
        self.mountPath = mountPath
        self.readOnly = readOnly
    }
}

// MARK: - VolumeMount (後方互換エイリアス)

/// 後方互換のため残すエイリアス。新規コードは VolumeSpec + ContainerVolumeMount を使うこと。
@available(*, deprecated, renamed: "VolumeSpec")
public typealias VolumeMount = VolumeSpec

// MARK: - ContainerRestarter

/// liveness probe 失敗時にコンテナを再起動するコールバックプロトコル。
/// PodRuntimeImpl が実装する(VM ごと再起動 — ADR-0006 Case A)。
public protocol ContainerRestarter: Sendable {
    /// 指定コンテナを再起動する。
    /// ADR-0006: コンテナ単独再起動は不可のため Pod の VM ごと再起動する。
    /// restartPolicy が Never の場合は何もしない。
    /// - podUID: Pod の UID
    /// - containerName: コンテナ名 (ログ用)
    func restartContainer(podUID: String, containerName: String) async
}

// MARK: - RestartPolicy

/// Pod の再起動ポリシー。K8s spec.restartPolicy と対応する。
public enum RestartPolicy: String, Sendable, Codable {
    /// 常に再起動する(デフォルト)
    case always = "Always"
    /// 失敗時のみ再起動する(exit code 非ゼロ)
    case onFailure = "OnFailure"
    /// 再起動しない
    case never = "Never"
}

// MARK: - DNSPolicy

/// Pod の DNS ポリシー。K8s spec.dnsPolicy と対応する。
public enum DNSPolicy: String, Sendable, Codable {
    /// クラスタ DNS (10.96.0.10) を使う。search ドメインも注入する。デフォルト。
    case clusterFirst = "ClusterFirst"
    /// ホスト (Mac) の /etc/resolv.conf をそのままコピーし、クラスタ DNS も追記する。
    case clusterFirstWithHostNet = "ClusterFirstWithHostNet"
    /// ホスト (Mac) の /etc/resolv.conf をそのままコピーする。
    case `default` = "Default"
    /// dnsConfig のみ使用する。
    case none = "None"
}

// MARK: - PodDNSConfig

/// Pod レベルの DNS 設定。K8s spec.dnsConfig と対応する。
public struct PodDNSConfig: Sendable, Codable {
    /// 上書きするネームサーバー IP リスト (dnsPolicy=None 等で使用)
    public let nameservers: [String]
    /// 上書きする search ドメインリスト
    public let searches: [String]
    /// resolv.conf の options 行に追記するエントリ (e.g. "ndots:5")
    public let options: [String]

    public init(nameservers: [String] = [], searches: [String] = [], options: [String] = []) {
        self.nameservers = nameservers
        self.searches = searches
        self.options = options
    }

    public static let empty = PodDNSConfig()
}

// MARK: - PodSpec

/// PodController → PodRuntime に渡す Pod 仕様。
/// SwiftkubeModel を PodRuntime に持ち込まずに済むよう薄いラッパーとして定義する。
public struct PodSpec: Sendable {
    public let uid: String
    public let namespace: String
    public let name: String
    /// init コンテナ (定義順に実行)
    public let initContainers: [ContainerSpec]
    /// 通常コンテナ
    public let containers: [ContainerSpec]
    /// Pod レベルのボリューム実体定義 (Resolver が hostPath まで実体化済み)
    public let volumes: [VolumeSpec]
    /// Pod に要求された CPU コア数(millicores → cores に変換済み)
    public let cpus: Int
    /// Pod に要求されたメモリバイト数
    public let memoryBytes: Int64
    /// 割当済み Pod IP。PodRuntime.startPod で IP 確定後に注入される。
    /// PodController 側から Resolver を呼ぶ時点では "" (空文字) でよい。
    /// downwardAPI status.podIP の env 注入は PodRuntime が IP 確定後に行う。
    public let podIP: String
    /// Pod の再起動ポリシー。デフォルトは .always。
    public let restartPolicy: RestartPolicy
    /// DNS ポリシー。デフォルトは .clusterFirst。
    public let dnsPolicy: DNSPolicy
    /// DNS 追加設定 (nameservers / searches / options の上書き)。
    public let dnsConfig: PodDNSConfig
    /// カーネルパスの上書き。nil の場合は PodRuntimeImpl のデフォルトカーネルを使う。
    /// ゲートウェイ VM など特定の Pod に別カーネルが必要な場合のみ設定する。
    public let kernelPathOverride: String?

    public init(
        uid: String,
        namespace: String,
        name: String,
        initContainers: [ContainerSpec] = [],
        containers: [ContainerSpec],
        volumes: [VolumeSpec] = [],
        cpus: Int = 1,
        memoryBytes: Int64 = 512 * 1024 * 1024,
        podIP: String = "",
        restartPolicy: RestartPolicy = .always,
        dnsPolicy: DNSPolicy = .clusterFirst,
        dnsConfig: PodDNSConfig = .empty,
        kernelPathOverride: String? = nil
    ) {
        self.uid = uid
        self.namespace = namespace
        self.name = name
        self.initContainers = initContainers
        self.containers = containers
        self.volumes = volumes
        self.cpus = cpus
        self.memoryBytes = memoryBytes
        self.podIP = podIP
        self.restartPolicy = restartPolicy
        self.dnsPolicy = dnsPolicy
        self.dnsConfig = dnsConfig
        self.kernelPathOverride = kernelPathOverride
    }

    /// IP 確定後に podIP を差し込んだ新しい PodSpec を返す。
    public func withPodIP(_ ip: String) -> PodSpec {
        PodSpec(
            uid: uid,
            namespace: namespace,
            name: name,
            initContainers: initContainers,
            containers: containers,
            volumes: volumes,
            cpus: cpus,
            memoryBytes: memoryBytes,
            podIP: ip,
            restartPolicy: restartPolicy,
            dnsPolicy: dnsPolicy,
            dnsConfig: dnsConfig,
            kernelPathOverride: kernelPathOverride
        )
    }
}

// MARK: - ContainerSpec

public struct ContainerSpec: Sendable {
    public let name: String
    public let image: String
    public let command: [String]
    public let args: [String]
    /// 解決済み環境変数 (plain value / valueFrom / envFrom すべて展開済み)
    public let env: [String: String]
    /// コンテナ別ボリュームマウント指定
    public let volumeMounts: [ContainerVolumeMount]

    public init(
        name: String,
        image: String,
        command: [String] = [],
        args: [String] = [],
        env: [String: String] = [:],
        volumeMounts: [ContainerVolumeMount] = []
    ) {
        self.name = name
        self.image = image
        self.command = command
        self.args = args
        self.env = env
        self.volumeMounts = volumeMounts
    }
}
