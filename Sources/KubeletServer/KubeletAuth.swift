import Foundation
import HTTPTypes

// MARK: - AuthPolicy

/// ハンドラごとの認証ポリシー。
enum AuthPolicy {
    /// 認証不要(healthz / readyz)。
    case anonymous
    /// Bearer token が必要(トークン認証のみ)。
    case authenticated
    /// Bearer token 認証 + SubjectAccessReview による認可が必要。
    case authorized(ResourceAttributesQuery)
}

// MARK: - AuthDecision

/// authorize() の判定結果。
enum AuthDecision {
    /// アクセス許可。
    case allow
    /// 401 Unauthorized — token が無い or 不正。
    case unauthorized
    /// 403 Forbidden — token は有効だが権限が不足。
    case forbidden
}

// MARK: - Bearer token extraction

/// `Authorization: Bearer <token>` ヘッダーからトークン文字列を抽出する。
///
/// - `Authorization` ヘッダーが無い場合は nil
/// - `Bearer ` プレフィックスが無い場合(Basic 等)は nil
/// - `Bearer ` の後が空文字の場合は nil
func extractBearerToken(from headers: HTTPFields) -> String? {
    guard let authorization = headers[.authorization] else {
        return nil
    }
    guard authorization.hasPrefix("Bearer ") else {
        return nil
    }
    let token = String(authorization.dropFirst("Bearer ".count))
    return token.isEmpty ? nil : token
}

// MARK: - authorize

/// `policy` に従いリクエストを認可する。
///
/// ## ポリシー別ルール
///
/// - `anonymous`: 常に `.allow`
/// - `authenticated`: token 抽出 → `reviewer.review()` → authenticated なら `.allow`
///   - reviewer nil(= `--auth-mode none`)→ `.allow`(回帰防止)
/// - `authorized(attrs)`: authenticated 確認 → SAR → allowed なら `.allow`、not allowed → `.forbidden`
///   - reviewer nil → `.allow`(回帰防止)
///   - accessReviewer nil(= `--auth-mode enforce`) → authenticated のみ確認で `.allow`(m9 互換)
///
/// ## 回帰防止デフォルト
/// - `reviewer` nil: 全ポリシーで `.allow`(m9 以前との互換)
/// - `accessReviewer` nil + `.authorized`: authenticated のみ確認(m9 モード = `enforce`)
func authorize(
    headers: HTTPFields,
    policy: AuthPolicy,
    reviewer: (any TokenReviewer)?,
    accessReviewer: (any AccessReviewer)? = nil
) async -> AuthDecision {
    switch policy {
    case .anonymous:
        return .allow

    case .authenticated:
        // reviewer nil = auth-mode none → 無認証通過(回帰防止)
        guard let reviewer else {
            return .allow
        }

        guard let token = extractBearerToken(from: headers) else {
            return .unauthorized
        }

        let result = await reviewer.review(token: token)
        return result.authenticated ? .allow : .unauthorized

    case .authorized(let attrs):
        // reviewer nil = auth-mode none → 無認証通過(回帰防止)
        guard let reviewer else {
            return .allow
        }

        // Step 1: token 認証
        guard let token = extractBearerToken(from: headers) else {
            return .unauthorized
        }

        let reviewResult = await reviewer.review(token: token)
        guard reviewResult.authenticated else {
            return .unauthorized
        }

        // Step 2: SubjectAccessReview(accessReviewer nil = enforce モード → authenticated のみで allow、m9 互換)
        guard let accessReviewer else {
            return .allow
        }

        guard let username = reviewResult.username else {
            // username なし = SAR 不能 → 403
            return .forbidden
        }

        let allowed = await accessReviewer.isAllowed(
            username: username,
            groups: reviewResult.groups,
            attributes: attrs
        )
        return allowed ? .allow : .forbidden
    }
}
