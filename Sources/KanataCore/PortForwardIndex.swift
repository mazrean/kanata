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
