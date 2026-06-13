import Foundation

// MARK: - PodLogIndex

/// KubeletServer が /containerLogs パス解決に使う (ns, podName) → UID ルックアップ。
///
/// PodController の informer キャッシュが実装する。
/// KanataCore に置くことで PodController ↔ KubeletServer の循環依存を回避する。
public protocol PodLogIndex: Sendable {
    /// `(namespace, podName)` から Pod UID を返す。Pod が見つからなければ `nil`。
    func podUID(namespace: String, name: String) async -> String?
}
