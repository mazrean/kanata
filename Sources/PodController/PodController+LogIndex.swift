import KanataCore

// MARK: - PodLogIndex 適合

/// PodController は informer キャッシュを使って (namespace, name) → UID を解決する。
/// KubeletServer の /containerLogs エンドポイントが Pod UID を取得するために使う。
extension PodController: PodLogIndex {
    public func podUID(namespace: String, name: String) async -> String? {
        guard let informer else { return nil }
        let cache = await informer.snapshot()
        for (uid, pod) in cache {
            guard pod.metadata?.namespace == namespace,
                  pod.metadata?.name == name else { continue }
            return uid
        }
        return nil
    }
}
