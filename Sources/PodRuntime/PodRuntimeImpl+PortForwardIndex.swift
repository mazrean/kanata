import KanataCore

// MARK: - PodRuntimeImpl: PortForwardIndex

extension PodRuntimeImpl: PortForwardIndex {
    /// (namespace, name) → podIP を返す。
    /// ShimEntry.pod に namespace/name/assignedIP が揃っているので直接引ける。
    public func podIP(namespace: String, name: String) async -> String? {
        runningShims.values.first { entry in
            entry.pod.namespace == namespace && entry.pod.name == name
        }.map { $0.assignedIP }
    }
}
