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

    public func startPod(pod: PodSpec) async throws -> PodRuntimeStatus {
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

    public func stopPod(uid: String, gracePeriod: Duration) async throws {
        stoppedPods.append(uid)
        statuses.removeValue(forKey: uid)
    }

    public func getPodStatus(uid: String) async throws -> PodRuntimeStatus? {
        statuses[uid]
    }

    public func recoverPods() async throws -> [PodRuntimeStatus] {
        recoveredPods
    }
}
