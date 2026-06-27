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

// MARK: - PodRuntimeImpl: PortForwardRunner

extension PodRuntimeImpl: PortForwardRunner {
    /// Returns (uid, containerName) for the given (namespace, name) pair.
    /// Used by KubeletServer to start an exec-relay port-forward session
    /// via `kanata-probe portforward` inside the pod VM.
    public func podExecTarget(namespace: String, name: String) async -> (uid: String, containerName: String)? {
        guard
            let entry = runningShims.values.first(where: {
                $0.pod.namespace == namespace && $0.pod.name == name
            })
        else { return nil }
        guard let containerName = entry.pod.containers.first?.name else { return nil }
        return (uid: entry.uid, containerName: containerName)
    }
}
