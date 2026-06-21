import CryptoKit
import Foundation
import KanataCore
import Logging

// MARK: - ResourceAttributesQuery

/// Value type representing the resourceAttributes of a SubjectAccessReview.
/// Also used as a cache key, so it conforms to Hashable & Sendable.
public struct ResourceAttributesQuery: Sendable, Hashable {
    public let verb: String
    public let resource: String
    /// Subresource (e.g., "metrics", "log"). Empty string means omitted.
    public let subresource: String
    /// Target namespace. Empty string for cluster-scoped resources.
    public let namespace: String
    /// Target resource name. Empty string for wildcard.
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

/// Protocol for determining resource operation authorization via the Kubernetes SubjectAccessReview API.
public protocol AccessReviewer: Sendable {
    func isAllowed(
        username: String,
        groups: [String],
        attributes: ResourceAttributesQuery
    ) async -> Bool
}

// MARK: - KubeSubjectAccessReviewer

/// Production implementation that calls the Kubernetes SubjectAccessReview API
/// (POST /apis/authorization.k8s.io/v1/subjectaccessreviews).
///
/// Short-lived cache of SHA256(user+groups+attrs) → Bool (TTL 30s, separate actor from TokenReview).
/// The same SA hits the cache even during high-frequency scraping by metrics-server.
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

    /// SHA256(cacheKey) → CacheEntry cache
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

        // Check cache hit
        if let entry = cache[cacheKey], entry.expiresAt > Date() {
            logger.debug(
                "SubjectAccessReviewer: cache hit",
                metadata: ["key": .string(String(cacheKey.prefix(8)))]
            )
            return entry.allowed
        }

        // Cache miss → call SubjectAccessReview API
        let allowed = await callSubjectAccessReview(
            username: username,
            groups: groups,
            attributes: attributes
        )

        // Update cache
        cache[cacheKey] = CacheEntry(
            allowed: allowed,
            expiresAt: Date().addingTimeInterval(ttl)
        )

        // Evict expired entries (prevent unbounded growth)
        let now = Date()
        cache = cache.filter { $0.value.expiresAt > now }

        return allowed
    }

    // MARK: - Private

    /// Cache key: SHA256(username + ":" + sortedGroups.joined(",") + ":" + serialized attrs)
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
