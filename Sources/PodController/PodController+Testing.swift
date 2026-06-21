import Foundation
import KanataCore
import Logging
import PodRuntime
import SwiftkubeModel

// MARK: - テスト用公開メソッド

extension PodController {
    /// テスト用: 非対応フィールドのバリデーションを直接呼ぶ。
    public func validatePodSpecForTest(_ pod: core.v1.Pod) -> String? {
        validatePodSpec(pod)
    }

    /// テスト用: emitEvent を直接呼んでイベントのメタデータを検証できるようにする。
    public func emitEventForTest(pod: core.v1.Pod, reason: String, message: String, eventType: String) async throws {
        try await emitEvent(pod: pod, reason: reason, message: message, eventType: eventType)
    }

    /// テスト用: apiserverPodName を直接呼んで mirror 名解決ロジックを検証できるようにする。
    public func apiserverPodNameForTest(_ pod: core.v1.Pod) -> String? {
        apiserverPodName(for: pod)
    }
}

// MARK: - FakePodRuntime

/// テスト用の PodRuntime 実装。
public final class FakePodRuntime: PodRuntime, @unchecked Sendable {
    public var startedPods: [String] = []
    public var stoppedPods: [String] = []
    public var statuses: [String: PodRuntimeStatus] = [:]
    public var recoveredPods: [PodRuntimeStatus] = []
    public var startError: Error? = nil

    public init() {}

    public func startPod(pod: PodSpec, nodeContext: NodeNetworkContext) async throws -> PodRuntimeStatus {
        if let err = startError { throw err }
        let status = PodRuntimeStatus(
            podUID: pod.uid,
            phase: "Running",
            podIP: "10.100.0.2",
            containerStatuses: pod.containers.map {
                ContainerRuntimeStatus(
                    name: $0.name,
                    ready: true,
                    image: $0.image,
                    imageID: "\($0.image)@sha256:fakehash",
                    containerID: "kanata://\(pod.uid)/\($0.name)",
                    startedAt: Date()
                )
            },
            startTime: Date()
        )
        startedPods.append(pod.uid)
        statuses[pod.uid] = status
        return status
    }

    /// stopPod が呼ばれたときの gracePeriod を uid でキーにして記録する。
    public var stoppedGracePeriods: [String: Duration] = [:]

    public func stopPod(uid: String, gracePeriod: Duration) async throws {
        stoppedPods.append(uid)
        stoppedGracePeriods[uid] = gracePeriod
        statuses.removeValue(forKey: uid)
    }

    public func getPodStatus(uid: String) async throws -> PodRuntimeStatus? {
        statuses[uid]
    }

    public func recoverPods() async throws -> [PodRuntimeStatus] {
        recoveredPods
    }

    public func allocatePodIP(uid: String) async throws -> String {
        "10.100.0.2"
    }

    public func releasePodIP(ip: String) async {
        // no-op in fake
    }

    public func reservePodIP(_ ip: String) async {
        // no-op in fake
    }

    public func setExitCallback(_ callback: @escaping @Sendable (String) async -> Void) async {
        // no-op in fake
    }

    public func stopAllPods(gracePeriodSeconds: UInt32) async {
        // no-op in fake
    }
}
