import Foundation
import KanataCore
import Logging
import PodRuntime
import SwiftkubeModel

// MARK: - Test-only public methods

extension PodController {
    /// Test-only: directly invokes unsupported-field validation.
    public func validatePodSpecForTest(_ pod: core.v1.Pod) -> String? {
        validatePodSpec(pod)
    }

    /// Test-only: directly calls emitEvent to allow verification of event metadata.
    public func emitEventForTest(pod: core.v1.Pod, reason: String, message: String, eventType: String) async throws {
        try await emitEvent(pod: pod, reason: reason, message: message, eventType: eventType)
    }

    /// Test-only: directly calls apiserverPodName to verify mirror name resolution logic.
    public func apiserverPodNameForTest(_ pod: core.v1.Pod) -> String? {
        apiserverPodName(for: pod)
    }
}

// MARK: - FakePodRuntime

/// Test implementation of PodRuntime.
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

    /// Records the gracePeriod keyed by uid when stopPod is called.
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

    public func execInPod(uid: String, containerID: String, args: [String]) async throws -> PodExecResult? {
        // no-op in fake — route injection is not tested at the fake runtime level
        return nil
    }
}
