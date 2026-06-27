// Sources/ClusterManager/ClusterConfig.swift
//
// kind-compatible YAML cluster configuration parser.
// Accepts: kind: Cluster, apiVersion (loosely tolerated), nodes[].role (required: control-plane|worker).
// Unknown keys emit a warning log and are ignored (to allow pasting kind configs as-is).

import Foundation
import Logging
import Yams

// MARK: - ClusterConfig (parse result)

/// Normalized cluster configuration read from a kind-compatible YAML.
///
/// The parse result is a pure value type normalized to:
/// "presence of control-plane + number of workers + per-node extraPortMappings".
/// Node name, port, and IP assignment are handled by the caller; this type is not concerned with them.
public struct ClusterConfig: Sendable, Equatable {
    /// Whether at least one node with the control-plane role exists.
    /// - Note: Per ADR-0023 D-1, v1 supports at most one; multiple are treated as one.
    public var hasControlPlane: Bool

    /// Number of worker-role nodes.
    public var workerCount: Int

    /// Per-node extraPortMappings.
    ///
    /// Index corresponds to the order of `nodes[]` in the YAML:
    /// control-plane comes first, followed by workers in order of appearance.
    /// Nodes that omit `extraPortMappings` in the YAML result in an empty array.
    public var nodePortMappings: [[ExtraPortMapping]]

    public init(
        hasControlPlane: Bool,
        workerCount: Int,
        nodePortMappings: [[ExtraPortMapping]] = []
    ) {
        self.hasControlPlane = hasControlPlane
        self.workerCount = workerCount
        self.nodePortMappings = nodePortMappings
    }
}

// MARK: - ClusterConfigParser

/// Parser that converts a kind-compatible YAML string into `ClusterConfig`.
public struct ClusterConfigParser {

    private let logger: Logger

    public init(logger: Logger) {
        self.logger = logger
    }

    /// Parses a YAML string and returns a `ClusterConfig`.
    ///
    /// - Throws `ClusterConfigError.unexpectedKind` if `kind` is not "Cluster".
    /// - Throws `ClusterConfigError.unknownRole` if `nodes[].role` is not "control-plane" or "worker".
    /// - Unknown keys emit a warning log and are ignored.
    public func parse(_ yaml: String) throws -> ClusterConfig {
        // Decode arbitrary YAML via Yams into [String: Any].
        // ClusterConfig uses only a minimal subset of the kind-compatible schema, so
        // parsing goes through a dictionary rather than strongly-typed Decodable,
        // naturally ignoring unknown keys.
        let raw: Any
        do {
            raw = try Yams.load(yaml: yaml) ?? [String: Any]()
        } catch {
            throw ClusterConfigError.parseFailure(error)
        }

        guard let dict = raw as? [String: Any] else {
            throw ClusterConfigError.parseFailure(
                ClusterConfigInternalError("YAML root is not a mapping"))
        }

        // kind validation
        if let kind = dict["kind"] as? String {
            guard kind == "Cluster" else {
                throw ClusterConfigError.unexpectedKind(kind)
            }
        } else {
            // Missing kind key: warn only (tolerated loosely)
            logger.warning("ClusterConfig: 'kind' key is absent; assuming 'Cluster'")
        }

        // apiVersion is tolerated loosely; just log it
        if let apiVersion = dict["apiVersion"] as? String {
            logger.debug("ClusterConfig: apiVersion=\(apiVersion)")
        }

        // Warn about unknown top-level keys
        let knownTopLevelKeys: Set<String> = ["kind", "apiVersion", "name", "nodes"]
        for key in dict.keys where !knownTopLevelKeys.contains(key) {
            logger.warning(
                "ClusterConfig: ignoring unknown key",
                metadata: ["key": .string(key)])
        }

        // Parse nodes
        var hasControlPlane = false
        var workerCount = 0
        var nodePortMappings: [[ExtraPortMapping]] = []

        if let nodes = dict["nodes"] as? [[String: Any]] {
            for (index, node) in nodes.enumerated() {
                // Warn about unknown node keys
                let knownNodeKeys: Set<String> = [
                    "role", "labels", "kubeadmConfigPatches", "extraMounts", "extraPortMappings",
                ]
                for key in node.keys where !knownNodeKeys.contains(key) {
                    logger.warning(
                        "ClusterConfig: ignoring unknown key in nodes[\(index)]",
                        metadata: ["key": .string(key)])
                }

                guard let role = node["role"] as? String else {
                    throw ClusterConfigError.missingRole(index: index)
                }

                switch role {
                case "control-plane":
                    hasControlPlane = true
                case "worker":
                    workerCount += 1
                default:
                    throw ClusterConfigError.unknownRole(role, index: index)
                }

                // Parse extraPortMappings (empty array if omitted)
                let mappings = parseExtraPortMappings(
                    node["extraPortMappings"],
                    nodeIndex: index
                )
                nodePortMappings.append(mappings)
            }
        } else if dict["nodes"] != nil {
            // nodes exists but is not an array
            logger.warning("ClusterConfig: 'nodes' has an unexpected type; ignoring")
        }

        return ClusterConfig(
            hasControlPlane: hasControlPlane,
            workerCount: workerCount,
            nodePortMappings: nodePortMappings
        )
    }
}

// MARK: - Error types

/// Errors thrown by `ClusterConfigParser`.
public enum ClusterConfigError: Error, Equatable {
    /// YAML parse failed (Yams-level error).
    case parseFailure(any Error)

    /// The `kind` field was something other than "Cluster".
    case unexpectedKind(String)

    /// `nodes[index].role` is absent.
    case missingRole(index: Int)

    /// `nodes[index].role` had an unknown value.
    case unknownRole(String, index: Int)

    public static func == (lhs: ClusterConfigError, rhs: ClusterConfigError) -> Bool {
        switch (lhs, rhs) {
        case (.parseFailure, .parseFailure): return true
        case (.unexpectedKind(let lhs), .unexpectedKind(let rhs)): return lhs == rhs
        case (.missingRole(let lhs), .missingRole(let rhs)): return lhs == rhs
        case (.unknownRole(let lr, let li), .unknownRole(let rr, let ri)):
            return lr == rr && li == ri
        default: return false
        }
    }
}

// MARK: - Internal utilities

private struct ClusterConfigInternalError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

extension ClusterConfigParser {
    /// Parses the `extraPortMappings` array from YAML and returns `[ExtraPortMapping]`.
    ///
    /// - Parameters:
    ///   - raw: Raw value of `nodes[nodeIndex]["extraPortMappings"]`. Returns `[]` if `nil` or not an array.
    ///   - nodeIndex: Node index used for log messages.
    /// - Returns: Parse result. Malformed entries emit a warning and are skipped.
    fileprivate func parseExtraPortMappings(_ raw: Any?, nodeIndex: Int) -> [ExtraPortMapping] {
        guard let rawArray = raw else {
            return []
        }
        guard let entries = rawArray as? [[String: Any]] else {
            logger.warning(
                "ClusterConfig: nodes[\(nodeIndex)].extraPortMappings has an unexpected type; ignoring"
            )
            return []
        }

        var result: [ExtraPortMapping] = []
        for (entryIndex, entry) in entries.enumerated() {
            guard let containerPort = entry["containerPort"] as? Int else {
                logger.warning(
                    "ClusterConfig: nodes[\(nodeIndex)].extraPortMappings[\(entryIndex)]: containerPort is invalid or missing; skipping this entry"
                )
                continue
            }
            guard let hostPort = entry["hostPort"] as? Int else {
                logger.warning(
                    "ClusterConfig: nodes[\(nodeIndex)].extraPortMappings[\(entryIndex)]: hostPort is invalid or missing; skipping this entry"
                )
                continue
            }
            let proto = entry["protocol"] as? String ?? "TCP"
            let listenAddr = entry["listenAddress"] as? String ?? "127.0.0.1"

            result.append(
                ExtraPortMapping(
                    containerPort: containerPort,
                    hostPort: hostPort,
                    protocol: proto,
                    listenAddress: listenAddr
                )
            )
        }
        return result
    }
}
