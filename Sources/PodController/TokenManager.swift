// TokenManager — ServiceAccount トークン管理 (M3-b)
//
// 責務:
//   - TokenRequest API (POST /api/v1/namespaces/{ns}/serviceaccounts/{name}/token) を
//     RawRestClient で直叩きしてトークンを取得する。
//     SwiftkubeClient の tokenRequests API は実装が壊れているため使わない。
//   - projected volume 向けにトークンをファイルとして提供する。
//   - 有効期限の 80% でリフレッシュするループを持つ (kubelet 準拠)。
//   - Task キャンセルで graceful 停止する。
//
// 設計原則 (ADR-0004):
//   API 解決は kanata 側。shim はトークンを持たない。
//   トークンはディスクに書く (将来 tmpfs 化予定)。
//
// 実機検証 (#20 完了条件):
//   kind 実機で発行したトークンが API に受理されること。

import Foundation
import KanataCore
import Logging

// MARK: - TokenRequest レスポンス型

private struct TokenRequestResponse: Decodable {
    struct Status: Decodable {
        let token: String
        let expirationTimestamp: String
    }
    let status: Status
}

// MARK: - TokenManager

/// ServiceAccount トークンの発行とリフレッシュを管理するコンポーネント。
///
/// 1 Pod につき 1 つの TokenManager を作成し、`run()` を Task でバックグラウンド実行する。
/// Pod 削除時は Task をキャンセルして停止する。
public actor TokenManager {
    private let namespace: String
    private let serviceAccountName: String
    private let podName: String
    private let podUID: String
    private let audiences: [String]
    private let expirationSeconds: Int64
    private let rawRestClient: any RawRestClient
    private let logger: Logger

    /// 最新のトークン (audience → token)。Resolver が saTokens として読む。
    private var tokens: [String: String] = [:]

    /// トークン更新時に通知するコールバック。
    /// PodController が Resolver を再呼び出しする際に使う。
    private var onRefresh: (@Sendable ([String: String]) async -> Void)?

    public init(
        namespace: String,
        serviceAccountName: String,
        podName: String,
        podUID: String,
        audiences: [String] = ["kubernetes.io"],
        expirationSeconds: Int64 = 3600,
        rawRestClient: any RawRestClient,
        logger: Logger
    ) {
        self.namespace = namespace
        self.serviceAccountName = serviceAccountName
        self.podName = podName
        self.podUID = podUID
        self.audiences = audiences
        self.expirationSeconds = expirationSeconds
        self.rawRestClient = rawRestClient
        self.logger = logger
    }

    // MARK: - Public API

    /// TokenManager を起動する。タスクキャンセルで停止。
    ///
    /// - Parameter onRefresh: トークンが発行/更新されたときに呼ばれるコールバック。
    public func run(onRefresh: @escaping @Sendable ([String: String]) async -> Void) async {
        self.onRefresh = onRefresh
        while !Task.isCancelled {
            do {
                try await issueAndScheduleRefresh()
            } catch is CancellationError {
                break
            } catch {
                if Task.isCancelled { break }
                logger.warning("TokenManager: token issue failed, retry in 30s",
                               metadata: [
                                "ns": .string(namespace),
                                "sa": .string(serviceAccountName),
                                "error": .string("\(error)"),
                               ])
                try? await Task.sleep(for: .seconds(30))
            }
        }
        logger.debug("TokenManager: stopped",
                     metadata: ["ns": .string(namespace), "sa": .string(serviceAccountName)])
    }

    /// 現在保持しているトークンを取得する。
    public func currentTokens() -> [String: String] {
        tokens
    }

    // MARK: - Private

    /// トークンを発行し、有効期限の 80% でリフレッシュするまでスリープする。
    private func issueAndScheduleRefresh() async throws {
        let newTokens = try await issueTokens()
        tokens = newTokens
        let cb = onRefresh
        await cb?(newTokens)

        // リフレッシュタイミング: expirationSeconds * 0.8
        let sleepSeconds = Double(expirationSeconds) * 0.8
        logger.debug("TokenManager: next refresh in \(Int(sleepSeconds))s",
                     metadata: ["ns": .string(namespace), "sa": .string(serviceAccountName)])
        try await Task.sleep(for: .seconds(sleepSeconds))
    }

    /// TokenRequest API を呼んで audience ごとのトークンを返す。
    private func issueTokens() async throws -> [String: String] {
        var result: [String: String] = [:]
        for audience in audiences {
            let token = try await issueToken(audience: audience)
            result[audience] = token
        }
        return result
    }

    /// POST /api/v1/namespaces/{ns}/serviceaccounts/{name}/token
    private func issueToken(audience: String) async throws -> String {
        let path = "/api/v1/namespaces/\(namespace)/serviceaccounts/\(serviceAccountName)/token"

        let body: [String: Any] = [
            "apiVersion": "authentication.k8s.io/v1",
            "kind": "TokenRequest",
            "spec": [
                "audiences": [audience],
                "expirationSeconds": expirationSeconds,
                "boundObjectRef": [
                    "apiVersion": "v1",
                    "kind": "Pod",
                    "name": podName,
                    "uid": podUID,
                ] as [String: Any],
            ] as [String: Any],
        ]

        let bodyData = try JSONSerialization.data(withJSONObject: body)
        let response = try await rawRestClient.post(path: path, body: bodyData)

        guard (200..<300).contains(response.statusCode) else {
            let bodyStr = response.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            throw TokenManagerError.apiError(statusCode: response.statusCode, body: bodyStr)
        }

        guard let responseData = response.body else {
            throw TokenManagerError.emptyResponse
        }

        let decoded = try JSONDecoder().decode(TokenRequestResponse.self, from: responseData)
        logger.info("TokenManager: token issued",
                    metadata: [
                     "ns": .string(namespace),
                     "sa": .string(serviceAccountName),
                     "audience": .string(audience),
                     "expires": .string(decoded.status.expirationTimestamp),
                    ])
        return decoded.status.token
    }
}

// MARK: - TokenManagerError

public enum TokenManagerError: Error, CustomStringConvertible {
    case apiError(statusCode: Int, body: String)
    case emptyResponse

    public var description: String {
        switch self {
        case .apiError(let code, let body):
            return "TokenRequest API error HTTP \(code): \(body)"
        case .emptyResponse:
            return "TokenRequest API returned empty response"
        }
    }
}
