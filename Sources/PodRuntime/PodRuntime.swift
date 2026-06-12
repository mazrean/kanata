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

    public init(
        name: String,
        ready: Bool,
        restartCount: Int32 = 0,
        image: String,
        imageID: String,
        containerID: String,
        startedAt: Date? = nil
    ) {
        self.name = name
        self.ready = ready
        self.restartCount = restartCount
        self.image = image
        self.imageID = imageID
        self.containerID = containerID
        self.startedAt = startedAt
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
    public let containerStatuses: [ContainerRuntimeStatus]
    public let startTime: Date?

    public init(
        podUID: String,
        phase: String,
        podIP: String? = nil,
        containerStatuses: [ContainerRuntimeStatus] = [],
        startTime: Date? = nil
    ) {
        self.podUID = podUID
        self.phase = phase
        self.podIP = podIP
        self.containerStatuses = containerStatuses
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
    func startPod(pod: PodSpec) async throws -> PodRuntimeStatus

    /// Pod を停止する。`gracePeriod` 経過後に強制終了する。
    func stopPod(uid: String, gracePeriod: Duration) async throws

    /// 指定 UID の Pod の現在状態を返す。shim が見つからなければ nil。
    func getPodStatus(uid: String) async throws -> PodRuntimeStatus?

    /// kanata 再起動後に実行中の shim を再接続して状態を復元する。
    func recoverPods() async throws -> [PodRuntimeStatus]
}

// MARK: - PodSpec

/// PodController → PodRuntime に渡す Pod 仕様。
/// SwiftkubeModel を PodRuntime に持ち込まずに済むよう薄いラッパーとして定義する。
public struct PodSpec: Sendable {
    public let uid: String
    public let namespace: String
    public let name: String
    public let containers: [ContainerSpec]
    /// Pod に要求された CPU コア数(millicores → cores に変換済み)
    public let cpus: Int
    /// Pod に要求されたメモリバイト数
    public let memoryBytes: Int64

    public init(
        uid: String,
        namespace: String,
        name: String,
        containers: [ContainerSpec],
        cpus: Int = 1,
        memoryBytes: Int64 = 512 * 1024 * 1024
    ) {
        self.uid = uid
        self.namespace = namespace
        self.name = name
        self.containers = containers
        self.cpus = cpus
        self.memoryBytes = memoryBytes
    }
}

// MARK: - ContainerSpec

public struct ContainerSpec: Sendable {
    public let name: String
    public let image: String
    public let command: [String]
    public let args: [String]
    public let env: [String: String]

    public init(
        name: String,
        image: String,
        command: [String] = [],
        args: [String] = [],
        env: [String: String] = [:]
    ) {
        self.name = name
        self.image = image
        self.command = command
        self.args = args
        self.env = env
    }
}
