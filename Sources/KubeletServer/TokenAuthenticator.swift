import CryptoKit
import Foundation
import KanataCore
import Logging

// MARK: - TokenReviewResult

/// Kubernetes TokenReview API の結果。
public struct TokenReviewResult: Sendable {
    public let authenticated: Bool
    /// 認証されたユーザー名("system:serviceaccount:kube-system:metrics-server" 等)。
    /// `authenticated` が false のとき nil。
    public let username: String?
    /// 認証されたユーザーが属するグループ("system:serviceaccounts" 等)。
    /// `authenticated` が false のとき空配列。
    public let groups: [String]

    public init(authenticated: Bool, username: String?, groups: [String] = []) {
        self.authenticated = authenticated
        self.username = username
        self.groups = groups
    }
}

// MARK: - TokenReviewer

/// Kubernetes TokenReview API でトークンを検証するプロトコル。
///
/// テスト用スタブと本番の KubeTokenReviewer を同一 DI ポイントで差し替える。
public protocol TokenReviewer: Sendable {
    func review(token: String) async -> TokenReviewResult
}

// MARK: - KubeTokenReviewer

/// Kubernetes TokenReview API (POST /apis/authentication.k8s.io/v1/tokenreviews) を呼び出す
/// 本番実装。
///
/// SHA256(token) → TokenReviewResult の短期キャッシュ(TTL 10s)で同一トークンの
/// 連続リクエストによる API 過負荷を防ぐ。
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

    /// SHA256(token hex) → CacheEntry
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

        // キャッシュヒット確認
        if let entry = cache[cacheKey], entry.expiresAt > Date() {
            logger.debug("TokenReviewer: cache hit", metadata: ["key": .string(String(cacheKey.prefix(8)))])
            return entry.result
        }

        // キャッシュミス → TokenReview API 呼び出し
        let result = await callTokenReview(token: token)

        // キャッシュ更新
        cache[cacheKey] = CacheEntry(
            result: result,
            expiresAt: Date().addingTimeInterval(ttl)
        )

        // 期限切れエントリを掃除(サイズ無制限防止)
        let now = Date()
        cache = cache.filter { $0.value.expiresAt > now }

        return result
    }

    // MARK: - Private

    private func sha256Hex(_ s: String) -> String {
        let data = Data(s.utf8)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func callTokenReview(token: String) async -> TokenReviewResult {
        let path = "/apis/authentication.k8s.io/v1/tokenreviews"

        let body: [String: Any] = [
            "apiVersion": "authentication.k8s.io/v1",
            "kind": "TokenReview",
            "spec": [
                "token": token,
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
