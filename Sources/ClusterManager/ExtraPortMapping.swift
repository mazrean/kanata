// Sources/ClusterManager/ExtraPortMapping.swift
//
// kind-compatible extraPortMappings entry.
// Describes the host port <-> container port mapping.
// Consumed by the B1 (LoadBalancer) / B2 (host port-forward) subsystems,
// so field names and default values strictly follow the kind v1alpha4 spec.

import Foundation

// MARK: - ExtraPortMapping

/// kind-compatible extraPortMappings entry. No ADR defined.
///
/// Maps 1:1 to `nodes[].extraPortMappings[]` in a kind YAML.
/// Default values follow the kind v1alpha4 spec:
///   - `protocol`      -> "TCP"
///   - `listenAddress` -> "127.0.0.1"
public struct ExtraPortMapping: Codable, Sendable, Equatable {
    /// Port number inside the container (Pod side).
    public var containerPort: Int

    /// Port number on the host side.
    public var hostPort: Int

    /// Protocol. "TCP" (default) / "UDP" / "SCTP".
    public var `protocol`: String

    /// Listen address on the host side. Default "127.0.0.1".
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
