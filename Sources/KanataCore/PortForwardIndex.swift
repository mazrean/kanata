import Foundation

// MARK: - PortForwardIndex

/// (ns, podName) → podIP lookup used by KubeletServer for /portForward.
///
/// Implemented by the PodController + PodRuntime combination.
/// Placed in KanataCore to avoid a circular dependency.
public protocol PortForwardIndex: Sendable {
    /// Returns the IP address of the Pod for the given `(namespace, podName)`. Returns `nil` if not found.
    func podIP(namespace: String, name: String) async -> String?
}

// MARK: - PortForwardRunner

/// (ns, podName) → (uid, containerName) lookup used by KubeletServer for exec-relay port-forward.
///
/// Replaces the direct host→podIP TCP dial with an in-VM exec tunnel via kanata-probe.
/// Placed in KanataCore to avoid a circular dependency.
public protocol PortForwardRunner: Sendable {
    /// Returns the pod UID and first app container name for the given `(namespace, podName)`.
    /// Returns `nil` if the pod is not found or has no containers.
    func podExecTarget(namespace: String, name: String) async -> (uid: String, containerName: String)?
}
