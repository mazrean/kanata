import Foundation
import HTTPTypes
import Testing

@testable import KubeletServer

// MARK: - FakeTokenReviewer / FakeAccessReviewer
//
// TokenAuthTests.swift のスタブと同型。同一ファイルに定義を重複させず、
// ここでは private 定義として持つ。

private actor WSFakeTokenReviewer: TokenReviewer {
    private let authenticated: Bool
    private let username: String?

    init(authenticated: Bool, username: String? = "test-user") {
        self.authenticated = authenticated
        self.username = username
    }

    func review(token: String) async -> TokenReviewResult {
        TokenReviewResult(authenticated: authenticated, username: username, groups: [])
    }
}

private actor WSFakeAccessReviewer: AccessReviewer {
    private let allowed: Bool

    init(allowed: Bool) {
        self.allowed = allowed
    }

    func isAllowed(username: String, groups: [String], attributes: ResourceAttributesQuery) async -> Bool {
        allowed
    }
}

// MARK: - WebSocketAuthTests

@Suite("WebSocketAuth")
struct WebSocketAuthTests {

    // MARK: - websocketAttrs: 純粋ヘルパーの attrs 生成検証
    //
    // M12 修正: exec/attach/portforward は全て nodes/proxy get に統一。
    // 本物の kubelet と同じ認可モデル: apiserver proxy → nodes/proxy get。
    // CN=kube-apiserver-kubelet-client の system:kubelet-api-admin は
    // nodes/proxy を許可するが pods/exec 等は不可。

    /// websocketAttrs は nodes/proxy get verb=get を返す。
    @Test("websocketAttrs: returns nodes/proxy get")
    func websocketAttrsNodesProxy() {
        let attrs = websocketAttrs(nodeName: "my-node")
        #expect(attrs.verb == "get")
        #expect(attrs.resource == "nodes")
        #expect(attrs.subresource == "proxy")
        // nodes はクラスタスコープなので namespace は空文字(クラスタスコープ扱い)
        #expect(attrs.namespace == "")
        #expect(attrs.name == "my-node")
    }

    // MARK: - authorize 分岐(WebSocket upgrade パスで使う組み合わせ)

    /// reviewer==nil(auth-mode none)のとき authorized policy でも .allow が返る(素通し・回帰防止)。
    @Test("authorize: reviewer nil → allow regardless of policy")
    func authorizeReviewerNilIsAllow() async {
        let attrs = websocketAttrs(nodeName: "test-node")
        let decision = await authorize(
            headers: HTTPFields(),
            policy: .authorized(attrs),
            reviewer: nil,
            accessReviewer: nil
        )
        #expect(decision == .allow)
    }

    /// exec: token なし → .unauthorized
    @Test("authorize exec: no token → unauthorized")
    func authorizeExecNoToken() async {
        let reviewer = WSFakeTokenReviewer(authenticated: true, username: "user")
        let attrs = websocketAttrs(nodeName: "test-node")
        let decision = await authorize(
            headers: HTTPFields(),
            policy: .authorized(attrs),
            reviewer: reviewer,
            accessReviewer: nil
        )
        #expect(decision == .unauthorized)
    }

    /// exec: 無効 token → .unauthorized
    @Test("authorize exec: invalid token → unauthorized")
    func authorizeExecInvalidToken() async {
        let reviewer = WSFakeTokenReviewer(authenticated: false, username: nil)
        let attrs = websocketAttrs(nodeName: "test-node")
        var headers = HTTPFields()
        headers[.authorization] = "Bearer bad-token"
        let decision = await authorize(
            headers: headers,
            policy: .authorized(attrs),
            reviewer: reviewer,
            accessReviewer: nil
        )
        #expect(decision == .unauthorized)
    }

    /// exec: SAR denied → .forbidden
    @Test("authorize exec: SAR denied → forbidden")
    func authorizeExecSARDenied() async {
        let reviewer = WSFakeTokenReviewer(authenticated: true, username: "user")
        let accessReviewer = WSFakeAccessReviewer(allowed: false)
        let attrs = websocketAttrs(nodeName: "test-node")
        var headers = HTTPFields()
        headers[.authorization] = "Bearer valid-token"
        let decision = await authorize(
            headers: headers,
            policy: .authorized(attrs),
            reviewer: reviewer,
            accessReviewer: accessReviewer
        )
        #expect(decision == .forbidden)
    }

    /// exec: SAR allowed → .allow
    @Test("authorize exec: SAR allowed → allow")
    func authorizeExecSARAllowed() async {
        let reviewer = WSFakeTokenReviewer(authenticated: true, username: "user")
        let accessReviewer = WSFakeAccessReviewer(allowed: true)
        let attrs = websocketAttrs(nodeName: "test-node")
        var headers = HTTPFields()
        headers[.authorization] = "Bearer valid-token"
        let decision = await authorize(
            headers: headers,
            policy: .authorized(attrs),
            reviewer: reviewer,
            accessReviewer: accessReviewer
        )
        #expect(decision == .allow)
    }

    /// attach: SAR allowed → .allow
    @Test("authorize attach: SAR allowed → allow")
    func authorizeAttachSARAllowed() async {
        let reviewer = WSFakeTokenReviewer(authenticated: true, username: "user")
        let accessReviewer = WSFakeAccessReviewer(allowed: true)
        let attrs = websocketAttrs(nodeName: "test-node")
        var headers = HTTPFields()
        headers[.authorization] = "Bearer valid-token"
        let decision = await authorize(
            headers: headers,
            policy: .authorized(attrs),
            reviewer: reviewer,
            accessReviewer: accessReviewer
        )
        #expect(decision == .allow)
    }

    /// attach: SAR denied → .forbidden
    @Test("authorize attach: SAR denied → forbidden")
    func authorizeAttachSARDenied() async {
        let reviewer = WSFakeTokenReviewer(authenticated: true, username: "user")
        let accessReviewer = WSFakeAccessReviewer(allowed: false)
        let attrs = websocketAttrs(nodeName: "test-node")
        var headers = HTTPFields()
        headers[.authorization] = "Bearer valid-token"
        let decision = await authorize(
            headers: headers,
            policy: .authorized(attrs),
            reviewer: reviewer,
            accessReviewer: accessReviewer
        )
        #expect(decision == .forbidden)
    }

    /// portforward: SAR allowed → .allow
    @Test("authorize portforward: SAR allowed → allow")
    func authorizePortforwardSARAllowed() async {
        let reviewer = WSFakeTokenReviewer(authenticated: true, username: "user")
        let accessReviewer = WSFakeAccessReviewer(allowed: true)
        let attrs = websocketAttrs(nodeName: "test-node")
        var headers = HTTPFields()
        headers[.authorization] = "Bearer valid-token"
        let decision = await authorize(
            headers: headers,
            policy: .authorized(attrs),
            reviewer: reviewer,
            accessReviewer: accessReviewer
        )
        #expect(decision == .allow)
    }

    /// portforward: SAR denied → .forbidden
    @Test("authorize portforward: SAR denied → forbidden")
    func authorizePortforwardSARDenied() async {
        let reviewer = WSFakeTokenReviewer(authenticated: true, username: "user")
        let accessReviewer = WSFakeAccessReviewer(allowed: false)
        let attrs = websocketAttrs(nodeName: "test-node")
        var headers = HTTPFields()
        headers[.authorization] = "Bearer valid-token"
        let decision = await authorize(
            headers: headers,
            policy: .authorized(attrs),
            reviewer: reviewer,
            accessReviewer: accessReviewer
        )
        #expect(decision == .forbidden)
    }

    // MARK: - 回帰: auth-mode none で nodes/proxy も allow

    /// reviewer==nil で nodes/proxy .allow になること(auth-mode none 回帰防止)。
    @Test("reviewer nil: nodes/proxy allow (auth-mode none regression)")
    func reviewerNilAllAllow() async {
        let attrs = websocketAttrs(nodeName: "test-node")
        let decision = await authorize(
            headers: HTTPFields(),
            policy: .authorized(attrs),
            reviewer: nil,
            accessReviewer: nil
        )
        #expect(decision == .allow)
    }
}
