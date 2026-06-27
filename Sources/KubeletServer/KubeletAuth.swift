import Foundation
import HTTPTypes
import Logging
import NIOSSL

// MARK: - AuthPolicy

/// Per-handler authentication policy.
enum AuthPolicy {
    /// No authentication required (healthz / readyz).
    case anonymous
    /// Bearer token required (token authentication only).
    case authenticated
    /// Bearer token authentication + SubjectAccessReview authorization required.
    case authorized(ResourceAttributesQuery)
}

// MARK: - AuthDecision

/// Result of an authorize() decision.
enum AuthDecision {
    /// Access granted.
    case allow
    /// 401 Unauthorized — no token or invalid token.
    case unauthorized
    /// 403 Forbidden — valid token but insufficient permissions.
    case forbidden
}

// MARK: - Bearer token extraction

/// Extracts the token string from an `Authorization: Bearer <token>` header.
///
/// - Returns nil if there is no `Authorization` header
/// - Returns nil if there is no `Bearer ` prefix (e.g., Basic)
/// - Returns nil if the string after `Bearer ` is empty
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

/// Authorizes a request according to `policy`.
///
/// ## Per-policy rules
///
/// - `anonymous`: always returns `.allow`
/// - `authenticated`: tries peer cert then token in order. Returns `.unauthorized` if neither is present.
///   - reviewer nil (= `--auth-mode none`) → `.allow` (regression guard, regardless of peer cert/token)
/// - `authorized(attrs)`: tries peer cert then token in order; runs SAR → allow/forbidden
///   - reviewer nil → `.allow` (regression guard)
///   - accessReviewer nil (= `--auth-mode enforce`) → allow with authenticated check only (m9 compatible)
///
/// ## peer cert authentication (M11 mTLS)
/// - If `peerCertificate` is non-nil and reviewer is non-nil: passes CN as user and O[] as groups to SAR.
///   - Falls back to token if CN is empty.
/// - If peer cert is nil: existing token logic (Bearer token → TokenReview → SAR).
///
/// ## Regression-guard defaults
/// - `reviewer` nil: `.allow` for all policies (compatibility with pre-m9)
/// - `accessReviewer` nil + `.authorized`: authenticated check only (m9 mode = `enforce`)
/// - no peer cert + no token: `.unauthorized` (401)
func authorize(
    headers: HTTPFields,
    policy: AuthPolicy,
    reviewer: (any TokenReviewer)?,
    accessReviewer: (any AccessReviewer)? = nil,
    peerCertificate: NIOSSLCertificate? = nil,
    logger: Logger? = nil
) async -> AuthDecision {
    // M11 mTLS diagnostic log: outputs presence, CN, and O of the peer cert at debug level.
    // Remove once the implementation stabilizes.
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
        // reviewer nil = auth-mode none → pass without authentication (regression guard, regardless of peer cert/token)
        guard let reviewer else {
            return .allow
        }

        // peer cert auth: use CN as the user (O is not needed for authenticated-only check).
        // If CN is non-empty, peer cert authentication succeeds → .allow.
        if let cert = peerCertificate,
            let cn = cert.subjectCN,
            !cn.isEmpty
        {
            return .allow
        }

        // token fallback
        guard let token = extractBearerToken(from: headers) else {
            return .unauthorized
        }
        let result = await reviewer.review(token: token)
        return result.authenticated ? .allow : .unauthorized

    case .authorized(let attrs):
        // reviewer nil = auth-mode none → pass without authentication (regression guard)
        guard let reviewer else {
            return .allow
        }

        // peer cert auth: pass CN/O as user/groups to SAR.
        // Use the peer cert path if CN is non-empty.
        if let cert = peerCertificate,
            let cn = cert.subjectCN,
            !cn.isEmpty
        {
            // accessReviewer nil = enforce mode → allow with authenticated check only (m9 compatible)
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

        // token fallback: Bearer token → TokenReview → SAR
        guard let token = extractBearerToken(from: headers) else {
            return .unauthorized
        }

        let reviewResult = await reviewer.review(token: token)
        guard reviewResult.authenticated else {
            return .unauthorized
        }

        // accessReviewer nil = enforce mode → allow with authenticated check only (m9 compatible)
        guard let accessReviewer else {
            return .allow
        }

        guard let username = reviewResult.username else {
            // no username = SAR not possible → 403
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
