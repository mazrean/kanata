import Foundation

// MARK: - PodLogIndex

/// (ns, podName) → UID lookup used by KubeletServer to resolve /containerLogs paths.
///
/// Implemented by the PodController informer cache.
/// Placed in KanataCore to avoid a circular dependency between PodController and KubeletServer.
public protocol PodLogIndex: Sendable {
    /// Returns the Pod UID for the given `(namespace, podName)`. Returns `nil` if the Pod is not found.
    func podUID(namespace: String, name: String) async -> String?
}
