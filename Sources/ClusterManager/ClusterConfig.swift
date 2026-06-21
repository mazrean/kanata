// Sources/ClusterManager/ClusterConfig.swift
//
// kind 互換 YAML クラスタ設定パーサ。
// 受理: kind: Cluster, apiVersion(緩く許容), nodes[].role(必須: control-plane|worker)。
// 未知キーは警告ログを出して無視する(kind の設定をそのまま貼れる体験を優先)。

import Foundation
import Logging
import Yams

// MARK: - ClusterConfig (パース結果)

/// kind 互換 YAML から読み取ったクラスタ構成の正規化結果。
///
/// パース結果は「control-plane の有無 + worker の個数 + ノードごとの extraPortMappings」
/// に正規化される純粋な値型。
/// ノード名・ポート・IP の割当は呼び出し側が行う(本型は関知しない)。
public struct ClusterConfig: Sendable, Equatable {
    /// control-plane ロールのノードが1つ以上存在するか。
    /// - Note: ADR-0023 D-1 通り、v1 では高々1つ。複数あっても 1 とみなす。
    public var hasControlPlane: Bool

    /// worker ロールのノード数。
    public var workerCount: Int

    /// ノードごとの extraPortMappings。
    ///
    /// インデックスは YAML の `nodes[]` の並び順に対応する:
    /// control-plane が先頭、以降は worker の出現順。
    /// YAML の `extraPortMappings` が省略されたノードは空配列となる。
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

/// kind 互換 YAML 文字列を `ClusterConfig` に変換するパーサ。
public struct ClusterConfigParser {

    private let logger: Logger

    public init(logger: Logger) {
        self.logger = logger
    }

    /// YAML 文字列をパースして `ClusterConfig` を返す。
    ///
    /// - `kind` が "Cluster" 以外の場合は `ClusterConfigError.unexpectedKind` を throw する。
    /// - `nodes[].role` が "control-plane"/"worker" 以外の場合は `ClusterConfigError.unknownRole` を throw する。
    /// - 未知のキーは警告ログを出して無視する。
    public func parse(_ yaml: String) throws -> ClusterConfig {
        // Yams で任意 YAML → [String: Any] にデコードする。
        // ClusterConfig は kind 互換スキーマの最小サブセットのみ使用するため、
        // 強型 Decodable ではなく辞書経由でパースし、未知キーを自然に無視する。
        let raw: Any
        do {
            raw = try Yams.load(yaml: yaml) ?? [String: Any]()
        } catch {
            throw ClusterConfigError.parseFailure(error)
        }

        guard let dict = raw as? [String: Any] else {
            throw ClusterConfigError.parseFailure(
                ClusterConfigInternalError("YAML ルートがマッピングではありません"))
        }

        // kind 検証
        if let kind = dict["kind"] as? String {
            guard kind == "Cluster" else {
                throw ClusterConfigError.unexpectedKind(kind)
            }
        } else {
            // kind キー欠如は警告のみ(緩く許容)
            logger.warning("ClusterConfig: 'kind' キーがありません。'Cluster' とみなします")
        }

        // apiVersion は緩く許容。ログだけ出す
        if let apiVersion = dict["apiVersion"] as? String {
            logger.debug("ClusterConfig: apiVersion=\(apiVersion)")
        }

        // 未知のトップレベルキーを警告
        let knownTopLevelKeys: Set<String> = ["kind", "apiVersion", "name", "nodes"]
        for key in dict.keys where !knownTopLevelKeys.contains(key) {
            logger.warning("ClusterConfig: 未知のキーを無視します",
                           metadata: ["key": .string(key)])
        }

        // nodes パース
        var hasControlPlane = false
        var workerCount = 0
        var nodePortMappings: [[ExtraPortMapping]] = []

        if let nodes = dict["nodes"] as? [[String: Any]] {
            for (index, node) in nodes.enumerated() {
                // 未知の node キーを警告
                let knownNodeKeys: Set<String> = [
                    "role", "labels", "kubeadmConfigPatches", "extraMounts", "extraPortMappings",
                ]
                for key in node.keys where !knownNodeKeys.contains(key) {
                    logger.warning("ClusterConfig: nodes[\(index)] の未知のキーを無視します",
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

                // extraPortMappings パース (省略時は空配列)
                let mappings = parseExtraPortMappings(
                    node["extraPortMappings"],
                    nodeIndex: index
                )
                nodePortMappings.append(mappings)
            }
        } else if dict["nodes"] != nil {
            // nodes が存在するが配列でない
            logger.warning("ClusterConfig: 'nodes' の型が想定外です。無視します")
        }

        return ClusterConfig(
            hasControlPlane: hasControlPlane,
            workerCount: workerCount,
            nodePortMappings: nodePortMappings
        )
    }
}

// MARK: - エラー型

/// `ClusterConfigParser` が throw するエラー。
public enum ClusterConfigError: Error, Equatable {
    /// YAML パースに失敗した(Yams レベルのエラー)。
    case parseFailure(any Error)

    /// `kind` フィールドが "Cluster" 以外だった。
    case unexpectedKind(String)

    /// `nodes[index].role` が存在しない。
    case missingRole(index: Int)

    /// `nodes[index].role` が未知の値だった。
    case unknownRole(String, index: Int)

    public static func == (lhs: ClusterConfigError, rhs: ClusterConfigError) -> Bool {
        switch (lhs, rhs) {
        case (.parseFailure, .parseFailure): return true
        case (.unexpectedKind(let l), .unexpectedKind(let r)): return l == r
        case (.missingRole(let l), .missingRole(let r)): return l == r
        case (.unknownRole(let lr, let li), .unknownRole(let rr, let ri)):
            return lr == rr && li == ri
        default: return false
        }
    }
}

// MARK: - 内部ユーティリティ

private struct ClusterConfigInternalError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

extension ClusterConfigParser {
    /// YAML の `extraPortMappings` 配列をパースして `[ExtraPortMapping]` を返す。
    ///
    /// - Parameters:
    ///   - raw: `nodes[nodeIndex]["extraPortMappings"]` の生値。`nil` または配列でない場合は `[]` を返す。
    ///   - nodeIndex: ログ用ノードインデックス。
    /// - Returns: パース結果。不正なエントリは警告を出してスキップする。
    fileprivate func parseExtraPortMappings(_ raw: Any?, nodeIndex: Int) -> [ExtraPortMapping] {
        guard let rawArray = raw else {
            return []
        }
        guard let entries = rawArray as? [[String: Any]] else {
            logger.warning(
                "ClusterConfig: nodes[\(nodeIndex)].extraPortMappings の型が想定外です。無視します"
            )
            return []
        }

        var result: [ExtraPortMapping] = []
        for (entryIndex, entry) in entries.enumerated() {
            guard let containerPort = entry["containerPort"] as? Int else {
                logger.warning(
                    "ClusterConfig: nodes[\(nodeIndex)].extraPortMappings[\(entryIndex)]: containerPort が不正または欠如しています。このエントリを無視します"
                )
                continue
            }
            guard let hostPort = entry["hostPort"] as? Int else {
                logger.warning(
                    "ClusterConfig: nodes[\(nodeIndex)].extraPortMappings[\(entryIndex)]: hostPort が不正または欠如しています。このエントリを無視します"
                )
                continue
            }
            let proto       = entry["protocol"]      as? String ?? "TCP"
            let listenAddr  = entry["listenAddress"]  as? String ?? "127.0.0.1"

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
