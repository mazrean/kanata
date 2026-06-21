import KanataCore

// MARK: - PodRuntimeImpl: PortForwardIndex

extension PodRuntimeImpl: PortForwardIndex {
    /// Returns podIP for the given (namespace, name) pair.
    /// ShimEntry.pod carries namespace/name/assignedIP so this can be looked up directly.
    public func podIP(namespace: String, name: String) async -> String? {
        runningShims.values.first { entry in
            entry.pod.namespace == namespace && entry.pod.name == name
        }.map { $0.assignedIP }
    }
}
