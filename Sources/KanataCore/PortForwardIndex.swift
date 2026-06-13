import Foundation

// MARK: - PortForwardIndex

/// KubeletServer が /portForward に使う (ns, podName) → podIP ルックアップ。
///
/// PodController + PodRuntime の組み合わせが実装する。
/// KanataCore に置くことで循環依存を回避する。
public protocol PortForwardIndex: Sendable {
    /// `(namespace, podName)` から Pod の IP アドレスを返す。見つからなければ `nil`。
    func podIP(namespace: String, name: String) async -> String?
}
