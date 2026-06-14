import CryptoKit
import Foundation
import KanataCore
import Logging

// MARK: - ResourceAttributesQuery

/// SubjectAccessReview の resourceAttributes を表す値型。
/// キャッシュキーとしても使用するため Hashable & Sendable。
public struct ResourceAttributesQuery: Sendable, Hashable {
    public let verb: String
    public let resource: String
    /// サブリソース("metrics", "log" 等)。空文字は省略扱い。
    public let subresource: String
    /// 対象 namespace。クラスタスコープリソースは空文字。
    public let namespace: String
    /// 対象リソース名。ワイルドカードは空文字。
    public let name: String

    public init(
        verb: String,
        resource: String,
        subresource: String = "",
        namespace: String = "",
        name: String = ""
    ) {
        self.verb = verb
        self.resource = resource
        self.subresource = subresource
        self.namespace = namespace
        self.name = name
    }
}

// MARK: - AccessReviewer

/// Kubernetes SubjectAccessReview API でリソース操作の認可を判定するプロトコル。
public protocol AccessReviewer: Sendable {
    func isAllowed(
        username: String,
        groups: [String],
        attributes: ResourceAttributesQuery
    ) async -> Bool
}

// MARK: - KubeSubjectAccessReviewer

/// Kubernetes SubjectAccessReview API
/// (POST /apis/authorization.k8s.io/v1/subjectaccessreviews)
/// を呼び出す本番実装。
///
/// SHA256(user+groups+attrs) → Bool の短期キャッシュ(TTL 30s、TokenReview と別 actor)。
/// metrics-server の高頻度スクレイプでも同一 SA はキャッシュヒットする。
public actor KubeSubjectAccessReviewer: AccessReviewer {

    // MARK: - Types

    private struct CacheEntry {
        let allowed: Bool
        let expiresAt: Date
    }

    // MARK: - Properties

    private let rawRestClient: any RawRestClient
    private let logger: Logger
    private let ttl: TimeInterval

    /// SHA256(cacheKey) → CacheEntry
    private var cache: [String: CacheEntry] = [:]

    // MARK: - Init

    public init(
        rawRestClient: any RawRestClient,
        logger: Logger,
        ttl: TimeInterval = 30
    ) {
        self.rawRestClient = rawRestClient
        self.logger = logger
        self.ttl = ttl
    }

    // MARK: - AccessReviewer

    public func isAllowed(
        username: String,
        groups: [String],
        attributes: ResourceAttributesQuery
    ) async -> Bool {
        let cacheKey = makeCacheKey(username: username, groups: groups, attributes: attributes)

        // キャッシュヒット確認
        if let entry = cache[cacheKey], entry.expiresAt > Date() {
            logger.debug(
                "SubjectAccessReviewer: cache hit",
                metadata: ["key": .string(String(cacheKey.prefix(8)))]
            )
            return entry.allowed
        }

        // キャッシュミス → SubjectAccessReview API 呼び出し
        let allowed = await callSubjectAccessReview(
            username: username,
            groups: groups,
            attributes: attributes
        )

        // キャッシュ更新
        cache[cacheKey] = CacheEntry(
            allowed: allowed,
            expiresAt: Date().addingTimeInterval(ttl)
        )

        // 期限切れエントリを掃除(サイズ無制限防止)
        let now = Date()
        cache = cache.filter { $0.value.expiresAt > now }

        return allowed
    }

    // MARK: - Private

    /// キャッシュキー: SHA256(username + ":" + sortedGroups.joined(",") + ":" + attrs直列化)
    private func makeCacheKey(
        username: String,
        groups: [String],
        attributes: ResourceAttributesQuery
    ) -> String {
        let raw =
            username + ":"
            + groups.sorted().joined(separator: ",") + ":"
            + attributes.verb + ":"
            + attributes.resource + ":"
            + attributes.subresource + ":"
            + attributes.namespace + ":"
            + attributes.name
        let data = Data(raw.utf8)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func callSubjectAccessReview(
        username: String,
        groups: [String],
        attributes: ResourceAttributesQuery
    ) async -> Bool {
        let path = "/apis/authorization.k8s.io/v1/subjectaccessreviews"

        var resourceAttributes: [String: Any] = [
            "verb":     attributes.verb,
            "resource": attributes.resource,
        ]
        if !attributes.subresource.isEmpty {
            resourceAttributes["subresource"] = attributes.subresource
        }
        if !attributes.namespace.isEmpty {
            resourceAttributes["namespace"] = attributes.namespace
        }
        if !attributes.name.isEmpty {
            resourceAttributes["name"] = attributes.name
        }

        let body: [String: Any] = [
            "apiVersion": "authorization.k8s.io/v1",
            "kind": "SubjectAccessReview",
            "spec": [
                "user":               username,
                "groups":             groups,
                "resourceAttributes": resourceAttributes,
            ] as [String: Any],
        ]

        let bodyData: Data
        do {
            bodyData = try JSONSerialization.data(withJSONObject: body)
        } catch {
            logger.error(
                "SubjectAccessReviewer: failed to serialize request",
                metadata: ["error": .string("\(error)")]
            )
            return false
        }

        let response: RawRestResponse
        do {
            response = try await rawRestClient.post(path: path, body: bodyData)
        } catch {
            logger.error(
                "SubjectAccessReviewer: API call failed",
                metadata: ["error": .string("\(error)")]
            )
            return false
        }

        guard (200..<300).contains(response.statusCode) else {
            let bodyStr = response.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            logger.warning(
                "SubjectAccessReviewer: API returned non-2xx",
                metadata: [
                    "statusCode": .stringConvertible(response.statusCode),
                    "body": .string(bodyStr),
                ]
            )
            return false
        }

        guard let responseData = response.body else {
            logger.warning("SubjectAccessReviewer: empty response body")
            return false
        }

        return parseSubjectAccessReviewResponse(responseData, username: username)
    }

    private func parseSubjectAccessReviewResponse(_ data: Data, username: String) -> Bool {
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let status = json["status"] as? [String: Any]
        else {
            logger.warning("SubjectAccessReviewer: failed to parse response JSON")
            return false
        }

        let allowed = status["allowed"] as? Bool ?? false

        logger.debug(
            "SubjectAccessReviewer: SAR result",
            metadata: [
                "username": .string(username),
                "allowed": .stringConvertible(allowed),
            ]
        )

        return allowed
    }
}
