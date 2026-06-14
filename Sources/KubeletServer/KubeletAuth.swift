import Foundation
import HTTPTypes

// MARK: - AuthPolicy

/// ハンドラごとの認証ポリシー。
enum AuthPolicy {
    /// 認証不要(healthz / readyz)。
    case anonymous
    /// Bearer token が必要(metrics, logs)。
    case authenticated
}

// MARK: - AuthDecision

/// authorize() の判定結果。
enum AuthDecision {
    /// アクセス許可。
    case allow
    /// 401 Unauthorized — token が無い or 不正。
    case unauthorized
    /// 403 Forbidden — token は有効だが権限が不足(将来の SubjectAccessReview 用に確保)。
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
/// - `anonymous`: 常に `.allow`
/// - `authenticated`: token 抽出 → `reviewer.review()` → `authenticated` なら `.allow`、
///   それ以外は `.unauthorized`
///
/// `reviewer` が nil(= `--auth-mode none`)のとき `authenticated` ポリシーでも `.allow`
/// を返す(回帰防止デフォルト)。
func authorize(
    headers: HTTPFields,
    policy: AuthPolicy,
    reviewer: (any TokenReviewer)?
) async -> AuthDecision {
    switch policy {
    case .anonymous:
        return .allow

    case .authenticated:
        // reviewer が nil = auth-mode none → 無認証通過(回帰防止)
        guard let reviewer else {
            return .allow
        }

        guard let token = extractBearerToken(from: headers) else {
            return .unauthorized
        }

        let result = await reviewer.review(token: token)
        return result.authenticated ? .allow : .unauthorized
    }
}
