import Foundation
import HTTPTypes
import Testing

@testable import KubeletServer

// MARK: - FakeTokenReviewer

/// Test stub. Controls the return value of review() by setting the authenticated flag externally.
private actor FakeTokenReviewer: TokenReviewer {
    private let authenticated: Bool
    private let username: String?
    private let groups: [String]

    init(authenticated: Bool, username: String? = nil, groups: [String] = []) {
        self.authenticated = authenticated
        self.username = username
        self.groups = groups
    }

    func review(token: String) async -> TokenReviewResult {
        TokenReviewResult(authenticated: authenticated, username: username, groups: groups)
    }
}

// MARK: - FakeAccessReviewer

/// Test stub. Controls the return value of isAllowed() by setting the allowed flag externally.
private actor FakeAccessReviewer: AccessReviewer {
    private let allowed: Bool
    /// Counter to track the number of invocations.
    private(set) var callCount: Int = 0

    init(allowed: Bool) {
        self.allowed = allowed
    }

    func isAllowed(
        username: String,
        groups: [String],
        attributes: ResourceAttributesQuery
    ) async -> Bool {
        callCount += 1
        return allowed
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
        // The Bearer prefix is case-sensitive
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

    @Test("authorize: authenticated policy, reviewer nil → allow (auth-mode none regression guard)")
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

    // MARK: - authorize (authorized policy)

    private var sampleAttrs: ResourceAttributesQuery {
        ResourceAttributesQuery(verb: "get", resource: "nodes", subresource: "metrics", name: "mynode")
    }

    @Test("authorize: authorized policy, reviewer nil → allow (auth-mode none regression guard)")
    func authorizeAuthorizedNoReviewer() async {
        let fields = HTTPFields()
        let decision = await authorize(
            headers: fields,
            policy: .authorized(sampleAttrs),
            reviewer: nil,
            accessReviewer: nil
        )
        #expect(decision == .allow)
    }

    @Test("authorize: authorized policy, no token → unauthorized")
    func authorizeAuthorizedNoToken() async {
        let fields = HTTPFields()
        let reviewer = FakeTokenReviewer(authenticated: true, username: "alice")
        let accessReviewer = FakeAccessReviewer(allowed: true)
        let decision = await authorize(
            headers: fields,
            policy: .authorized(sampleAttrs),
            reviewer: reviewer,
            accessReviewer: accessReviewer
        )
        #expect(decision == .unauthorized)
    }

    @Test("authorize: authorized policy, invalid token → unauthorized")
    func authorizeAuthorizedInvalidToken() async {
        var fields = HTTPFields()
        fields[.authorization] = "Bearer badtoken"
        let reviewer = FakeTokenReviewer(authenticated: false)
        let accessReviewer = FakeAccessReviewer(allowed: true)
        let decision = await authorize(
            headers: fields,
            policy: .authorized(sampleAttrs),
            reviewer: reviewer,
            accessReviewer: accessReviewer
        )
        #expect(decision == .unauthorized)
    }

    @Test("authorize: authorized policy, valid token, accessReviewer nil → allow (enforce=m9 compat)")
    func authorizeAuthorizedNoAccessReviewer() async {
        var fields = HTTPFields()
        fields[.authorization] = "Bearer validtoken"
        let reviewer = FakeTokenReviewer(authenticated: true, username: "alice")
        let decision = await authorize(
            headers: fields,
            policy: .authorized(sampleAttrs),
            reviewer: reviewer,
            accessReviewer: nil
        )
        #expect(decision == .allow)
    }

    @Test("authorize: authorized policy, valid token, SAR allowed → allow")
    func authorizeAuthorizedSARAllowed() async {
        var fields = HTTPFields()
        fields[.authorization] = "Bearer validtoken"
        let reviewer = FakeTokenReviewer(authenticated: true, username: "alice", groups: ["system:serviceaccounts"])
        let accessReviewer = FakeAccessReviewer(allowed: true)
        let decision = await authorize(
            headers: fields,
            policy: .authorized(sampleAttrs),
            reviewer: reviewer,
            accessReviewer: accessReviewer
        )
        #expect(decision == .allow)
    }

    @Test("authorize: authorized policy, valid token, SAR not allowed → forbidden")
    func authorizeAuthorizedSARForbidden() async {
        var fields = HTTPFields()
        fields[.authorization] = "Bearer validtoken"
        let reviewer = FakeTokenReviewer(authenticated: true, username: "alice")
        let accessReviewer = FakeAccessReviewer(allowed: false)
        let decision = await authorize(
            headers: fields,
            policy: .authorized(sampleAttrs),
            reviewer: reviewer,
            accessReviewer: accessReviewer
        )
        #expect(decision == .forbidden)
    }

    @Test("authorize: authorized policy, authenticated but username nil → forbidden")
    func authorizeAuthorizedNoUsername() async {
        var fields = HTTPFields()
        fields[.authorization] = "Bearer validtoken"
        // authenticated=true with username=nil is possible (unexpected but guarded defensively)
        let reviewer = FakeTokenReviewer(authenticated: true, username: nil)
        let accessReviewer = FakeAccessReviewer(allowed: true)
        let decision = await authorize(
            headers: fields,
            policy: .authorized(sampleAttrs),
            reviewer: reviewer,
            accessReviewer: accessReviewer
        )
        #expect(decision == .forbidden)
    }
}
