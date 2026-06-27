import KanataCore

// MARK: - PodLogIndex conformance

/// PodController uses the informer cache to resolve (namespace, name) → UID.
/// Used by the KubeletServer /containerLogs endpoint to obtain the Pod UID.
extension PodController: PodLogIndex {
    public func podUID(namespace: String, name: String) async -> String? {
        guard let informer else { return nil }
        let cache = await informer.snapshot()
        for (uid, pod) in cache {
            guard pod.metadata?.namespace == namespace,
                pod.metadata?.name == name
            else { continue }
            return uid
        }
        return nil
    }
}
