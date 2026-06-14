import Foundation
import HTTPTypes
import Testing

@testable import KubeletServer

// MARK: - FakeTokenReviewer

/// テスト用スタブ。authenticated フラグを外部からセットして review() の返値を制御する。
private actor FakeTokenReviewer: TokenReviewer {
    private let authenticated: Bool
    private let username: String?

    init(authenticated: Bool, username: String? = nil) {
        self.authenticated = authenticated
        self.username = username
    }

    func review(token: String) async -> TokenReviewResult {
        TokenReviewResult(authenticated: authenticated, username: username)
    }
}

// MARK: - TokenAuthTests

@Suite("TokenAuth")
struct TokenAuthTests {

    // MARK: - extractBearerToken

    @Test("extractBearerToken: valid Bearer token")
    func extractBearerValid() {
        var fields = HTTPFields()
        fields[.authorization] = "Bearer mytoken123"
        let token = extractBearerToken(from: fields)
        #expect(token == "mytoken123")
    }

    @Test("extractBearerToken: no Authorization header → nil")
    func extractBearerMissing() {
        let fields = HTTPFields()
        let token = extractBearerToken(from: fields)
        #expect(token == nil)
    }

    @Test("extractBearerToken: Basic auth → nil")
    func extractBearerBasic() {
        var fields = HTTPFields()
        fields[.authorization] = "Basic dXNlcjpwYXNz"
        let token = extractBearerToken(from: fields)
        #expect(token == nil)
    }

    @Test("extractBearerToken: Bearer with empty value → nil")
    func extractBearerEmpty() {
        var fields = HTTPFields()
        fields[.authorization] = "Bearer "
        let token = extractBearerToken(from: fields)
        #expect(token == nil)
    }

    @Test("extractBearerToken: lowercase bearer → nil")
    func extractBearerLowercase() {
        var fields = HTTPFields()
        fields[.authorization] = "bearer mytoken"
        let token = extractBearerToken(from: fields)
        // Bearer プレフィックスは大文字小文字を区別する
        #expect(token == nil)
    }

    @Test("extractBearerToken: token with spaces and dots")
    func extractBearerComplex() {
        var fields = HTTPFields()
        fields[.authorization] = "Bearer eyJhbGciOiJSUzI1NiJ9.payload.sig"
        let token = extractBearerToken(from: fields)
        #expect(token == "eyJhbGciOiJSUzI1NiJ9.payload.sig")
    }

    // MARK: - authorize (anonymous policy)

    @Test("authorize: anonymous policy → always allow regardless of headers")
    func authorizeAnonymousAlwaysAllow() async {
        let fields = HTTPFields()
        let reviewer = FakeTokenReviewer(authenticated: false)
        let decision = await authorize(headers: fields, policy: .anonymous, reviewer: reviewer)
        #expect(decision == .allow)
    }

    @Test("authorize: anonymous policy → allow even without reviewer")
    func authorizeAnonymousNoReviewer() async {
        let fields = HTTPFields()
        let decision = await authorize(headers: fields, policy: .anonymous, reviewer: nil)
        #expect(decision == .allow)
    }

    // MARK: - authorize (authenticated policy, reviewer nil = auth-mode none)

    @Test("authorize: authenticated policy, reviewer nil → allow (auth-mode none 回帰防止)")
    func authorizeAuthenticatedNoReviewer() async {
        let fields = HTTPFields()
        let decision = await authorize(headers: fields, policy: .authenticated, reviewer: nil)
        #expect(decision == .allow)
    }

    // MARK: - authorize (authenticated policy, with reviewer)

    @Test("authorize: authenticated policy, no token → unauthorized")
    func authorizeAuthenticatedNoToken() async {
        let fields = HTTPFields()
        let reviewer = FakeTokenReviewer(authenticated: true)
        let decision = await authorize(headers: fields, policy: .authenticated, reviewer: reviewer)
        #expect(decision == .unauthorized)
    }

    @Test("authorize: authenticated policy, invalid token (reviewer returns false) → unauthorized")
    func authorizeAuthenticatedInvalidToken() async {
        var fields = HTTPFields()
        fields[.authorization] = "Bearer invalidtoken"
        let reviewer = FakeTokenReviewer(authenticated: false)
        let decision = await authorize(headers: fields, policy: .authenticated, reviewer: reviewer)
        #expect(decision == .unauthorized)
    }

    @Test("authorize: authenticated policy, valid token (reviewer returns true) → allow")
    func authorizeAuthenticatedValidToken() async {
        var fields = HTTPFields()
        fields[.authorization] = "Bearer validtoken"
        let reviewer = FakeTokenReviewer(authenticated: true, username: "system:serviceaccount:kube-system:metrics-server")
        let decision = await authorize(headers: fields, policy: .authenticated, reviewer: reviewer)
        #expect(decision == .allow)
    }

    @Test("authorize: authenticated policy, Basic auth (non-Bearer) → unauthorized")
    func authorizeAuthenticatedBasicAuth() async {
        var fields = HTTPFields()
        fields[.authorization] = "Basic dXNlcjpwYXNz"
        let reviewer = FakeTokenReviewer(authenticated: true)
        let decision = await authorize(headers: fields, policy: .authenticated, reviewer: reviewer)
        #expect(decision == .unauthorized)
    }
}
