import CryptoKit
import Foundation
import KanataCore
import Logging

// MARK: - TokenReviewResult

/// Result of the Kubernetes TokenReview API.
public struct TokenReviewResult: Sendable {
    public let authenticated: Bool
    /// Authenticated username (e.g., "system:serviceaccount:kube-system:metrics-server").
    /// nil when `authenticated` is false.
    public let username: String?
    /// Groups the authenticated user belongs to (e.g., "system:serviceaccounts").
    /// Empty array when `authenticated` is false.
    public let groups: [String]

    public init(authenticated: Bool, username: String?, groups: [String] = []) {
        self.authenticated = authenticated
        self.username = username
        self.groups = groups
    }
}

// MARK: - TokenReviewer

/// Protocol for validating tokens via the Kubernetes TokenReview API.
///
/// Allows swapping between a test stub and the production KubeTokenReviewer at the same DI point.
public protocol TokenReviewer: Sendable {
    func review(token: String) async -> TokenReviewResult
}

// MARK: - KubeTokenReviewer

/// Production implementation that calls the Kubernetes TokenReview API
/// (POST /apis/authentication.k8s.io/v1/tokenreviews).
///
/// Short-lived cache of SHA256(token) → TokenReviewResult (TTL 10s) prevents
/// API overload from consecutive requests with the same token.
public actor KubeTokenReviewer: TokenReviewer {

    // MARK: - Types

    private struct CacheEntry {
        let result: TokenReviewResult
        let expiresAt: Date
    }

    // MARK: - Properties

    private let rawRestClient: any RawRestClient
    private let logger: Logger
    private let ttl: TimeInterval

    /// SHA256(token hex) → CacheEntry cache
    private var cache: [String: CacheEntry] = [:]

    // MARK: - Init

    public init(
        rawRestClient: any RawRestClient,
        logger: Logger,
        ttl: TimeInterval = 10
    ) {
        self.rawRestClient = rawRestClient
        self.logger = logger
        self.ttl = ttl
    }

    // MARK: - TokenReviewer

    public func review(token: String) async -> TokenReviewResult {
        let cacheKey = sha256Hex(token)

        // Check cache hit
        if let entry = cache[cacheKey], entry.expiresAt > Date() {
            logger.debug("TokenReviewer: cache hit", metadata: ["key": .string(String(cacheKey.prefix(8)))])
            return entry.result
        }

        // Cache miss → call TokenReview API
        let result = await callTokenReview(token: token)

        // Update cache
        cache[cacheKey] = CacheEntry(
            result: result,
            expiresAt: Date().addingTimeInterval(ttl)
        )

        // Evict expired entries (prevent unbounded growth)
        let now = Date()
        cache = cache.filter { $0.value.expiresAt > now }

        return result
    }

    // MARK: - Private

    private func sha256Hex(_ string: String) -> String {
        let data = Data(string.utf8)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func callTokenReview(token: String) async -> TokenReviewResult {
        let path = "/apis/authentication.k8s.io/v1/tokenreviews"

        let body: [String: Any] = [
            "apiVersion": "authentication.k8s.io/v1",
            "kind": "TokenReview",
            "spec": [
                "token": token
            ] as [String: Any],
        ]

        let bodyData: Data
        do {
            bodyData = try JSONSerialization.data(withJSONObject: body)
        } catch {
            logger.error("TokenReviewer: failed to serialize request", metadata: ["error": .string("\(error)")])
            return TokenReviewResult(authenticated: false, username: nil)
        }

        let response: RawRestResponse
        do {
            response = try await rawRestClient.post(path: path, body: bodyData)
        } catch {
            logger.error("TokenReviewer: API call failed", metadata: ["error": .string("\(error)")])
            return TokenReviewResult(authenticated: false, username: nil)
        }

        guard (200..<300).contains(response.statusCode) else {
            let bodyStr = response.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            logger.warning(
                "TokenReviewer: API returned non-2xx",
                metadata: [
                    "statusCode": .stringConvertible(response.statusCode),
                    "body": .string(bodyStr),
                ]
            )
            return TokenReviewResult(authenticated: false, username: nil)
        }

        guard let responseData = response.body else {
            logger.warning("TokenReviewer: empty response body")
            return TokenReviewResult(authenticated: false, username: nil)
        }

        return parseTokenReviewResponse(responseData)
    }

    private func parseTokenReviewResponse(_ data: Data) -> TokenReviewResult {
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let status = json["status"] as? [String: Any]
        else {
            logger.warning("TokenReviewer: failed to parse response JSON")
            return TokenReviewResult(authenticated: false, username: nil)
        }

        let authenticated = status["authenticated"] as? Bool ?? false

        let username: String?
        let groups: [String]
        if authenticated, let user = status["user"] as? [String: Any] {
            username = user["username"] as? String
            groups = user["groups"] as? [String] ?? []
        } else {
            username = nil
            groups = []
        }

        logger.debug(
            "TokenReviewer: review result",
            metadata: [
                "authenticated": .stringConvertible(authenticated),
                "username": .string(username ?? "(none)"),
                "groups": .string(groups.joined(separator: ",")),
            ]
        )

        return TokenReviewResult(authenticated: authenticated, username: username, groups: groups)
    }
}
