import Foundation
import HTTPTypes
import Logging
import NIOSSL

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
/// - `authenticated`: peer cert → token の順に試みる。どちらもなければ `.unauthorized`
///   - reviewer nil(= `--auth-mode none`)→ `.allow`(回帰防止、peer cert/token に関わらず)
/// - `authorized(attrs)`: peer cert → token の順に試みて SAR → allow/forbidden
///   - reviewer nil → `.allow`(回帰防止)
///   - accessReviewer nil(= `--auth-mode enforce`) → authenticated のみで allow(m9 互換)
///
/// ## peer cert 認証(M11 mTLS)
/// - `peerCertificate` が非 nil かつ reviewer が非 nil の場合: CN をユーザ、O[] をグループとして SAR に渡す。
///   - CN が空文字の場合は peer cert 認証を使わず token にフォールバック。
/// - peer cert が nil の場合: 既存の token ロジック(Bearer token → TokenReview → SAR)。
///
/// ## 回帰防止デフォルト
/// - `reviewer` nil: 全ポリシーで `.allow`(m9 以前との互換)
/// - `accessReviewer` nil + `.authorized`: authenticated のみ確認(m9 モード = `enforce`)
/// - peer cert なし + token なし: `.unauthorized`(401)
func authorize(
    headers: HTTPFields,
    policy: AuthPolicy,
    reviewer: (any TokenReviewer)?,
    accessReviewer: (any AccessReviewer)? = nil,
    peerCertificate: NIOSSLCertificate? = nil,
    logger: Logger? = nil
) async -> AuthDecision {
    // M11 mTLS 診断ログ: peer cert の存在・CN・O を debug 出力する。
    // 本実装安定後に削除する。
    if let logger {
        let present = peerCertificate != nil
        let cn = peerCertificate?.subjectCN ?? ""
        let orgs = peerCertificate?.subjectOrganizations ?? []
        logger.debug(
            "[mTLS-diag] authorize entry",
            metadata: [
                "present": .string("\(present)"),
                "cn": .string(cn),
                "orgs": .string(orgs.joined(separator: ",")),
                "hasToken": .string("\(extractBearerToken(from: headers) != nil)"),
            ]
        )
    }

    switch policy {
    case .anonymous:
        return .allow

    case .authenticated:
        // reviewer nil = auth-mode none → 無認証通過(回帰防止、peer cert/token に関わらず)
        guard let reviewer else {
            return .allow
        }

        // peer cert 認証: CN を user として使う(O は authenticated のみでは不要)。
        // CN が空文字でなければ peer cert 認証が成立 → .allow。
        if let cert = peerCertificate,
           let cn = cert.subjectCN,
           !cn.isEmpty
        {
            return .allow
        }

        // token フォールバック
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

        // peer cert 認証: CN/O を user/groups として SAR に渡す。
        // CN が空文字でなければ peer cert パスを使う。
        if let cert = peerCertificate,
           let cn = cert.subjectCN,
           !cn.isEmpty
        {
            // accessReviewer nil = enforce モード → authenticated のみで allow(m9 互換)
            guard let accessReviewer else {
                return .allow
            }
            let orgs = cert.subjectOrganizations
            let allowed = await accessReviewer.isAllowed(
                username: cn,
                groups: orgs,
                attributes: attrs
            )
            return allowed ? .allow : .forbidden
        }

        // token フォールバック: Bearer token → TokenReview → SAR
        guard let token = extractBearerToken(from: headers) else {
            return .unauthorized
        }

        let reviewResult = await reviewer.review(token: token)
        guard reviewResult.authenticated else {
            return .unauthorized
        }

        // accessReviewer nil = enforce モード → authenticated のみで allow(m9 互換)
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
