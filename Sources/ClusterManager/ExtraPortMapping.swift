// Sources/ClusterManager/ExtraPortMapping.swift
//
// kind 互換の extraPortMappings エントリ。
// host 側ポート ↔ コンテナ側ポートの対応を記述する。
// B1(LoadBalancer)/B2(host port-forward) チームが参照するので
// フィールド名・デフォルト値を kind v1alpha4 仕様に厳密に合わせる。

import Foundation

// MARK: - ExtraPortMapping

/// kind 互換の extraPortMappings エントリ。ADR 未定義。
///
/// kind YAML の `nodes[].extraPortMappings[]` と 1:1 対応する。
/// デフォルト値は kind v1alpha4 の仕様に準拠:
///   - `protocol`      → "TCP"
///   - `listenAddress` → "127.0.0.1"
public struct ExtraPortMapping: Codable, Sendable, Equatable {
    /// コンテナ内(Pod 側)のポート番号。
    public var containerPort: Int

    /// ホスト側のポート番号。
    public var hostPort: Int

    /// プロトコル。"TCP"(デフォルト) / "UDP" / "SCTP"。
    public var `protocol`: String

    /// ホスト側のリッスンアドレス。デフォルト "127.0.0.1"。
    public var listenAddress: String

    public init(
        containerPort: Int,
        hostPort: Int,
        protocol: String = "TCP",
        listenAddress: String = "127.0.0.1"
    ) {
        self.containerPort = containerPort
        self.hostPort = hostPort
        self.protocol = `protocol`
        self.listenAddress = listenAddress
    }
}
