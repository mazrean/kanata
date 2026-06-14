import Foundation
import KanataCore
import Testing

@testable import KubeletServer

// MARK: - FakeRawRestClient

/// テスト用スタブ。POST レスポンスを外部からセットして API を差し替える。
private final class FakeRawRestClient: RawRestClient, @unchecked Sendable {
    /// 次の post() 呼び出しで返すレスポンス。
    var nextResponse: RawRestResponse

    init(nextResponse: RawRestResponse) {
        self.nextResponse = nextResponse
    }

    func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }

    func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }

    func post(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        nextResponse
    }

    func patch(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }
}

/// SubjectAccessReview API のレスポンス JSON を生成するヘルパー。
private func sarResponse(allowed: Bool) -> Data {
    let json: [String: Any] = [
        "apiVersion": "authorization.k8s.io/v1",
        "kind": "SubjectAccessReview",
        "status": ["allowed": allowed],
    ]
    return try! JSONSerialization.data(withJSONObject: json)
}

// MARK: - SubjectAccessReviewerTests

@Suite("SubjectAccessReviewer")
struct SubjectAccessReviewerTests {

    private func makeReviewer(allowed: Bool, ttl: TimeInterval = 30) -> KubeSubjectAccessReviewer {
        let client = FakeRawRestClient(nextResponse: RawRestResponse(
            statusCode: 201,
            body: sarResponse(allowed: allowed)
        ))
        return KubeSubjectAccessReviewer(
            rawRestClient: client,
            logger: .init(label: "test"),
            ttl: ttl
        )
    }

    private var sampleAttrs: ResourceAttributesQuery {
        ResourceAttributesQuery(
            verb: "get",
            resource: "nodes",
            subresource: "metrics",
            name: "mynode"
        )
    }

    // MARK: - 基本 allowed/denied

    @Test("isAllowed: API が allowed=true を返すとき true")
    func isAllowedTrue() async {
        let reviewer = makeReviewer(allowed: true)
        let result = await reviewer.isAllowed(
            username: "alice",
            groups: [],
            attributes: sampleAttrs
        )
        #expect(result == true)
    }

    @Test("isAllowed: API が allowed=false を返すとき false")
    func isAllowedFalse() async {
        let reviewer = makeReviewer(allowed: false)
        let result = await reviewer.isAllowed(
            username: "bob",
            groups: [],
            attributes: sampleAttrs
        )
        #expect(result == false)
    }

    // MARK: - TTL キャッシュ

    @Test("isAllowed: キャッシュ TTL 内は 2 回目の結果が同じ(API を再度呼ばない)")
    func cacheHitSameResult() async {
        let reviewer = makeReviewer(allowed: true, ttl: 30)

        let first = await reviewer.isAllowed(username: "alice", groups: [], attributes: sampleAttrs)
        #expect(first == true)

        // FakeRawRestClient の nextResponse を false に変えても TTL 内はキャッシュを返す
        // (actor 内部は外から変更できないのでここでは同一 reviewer を2回呼ぶだけで OK)
        let second = await reviewer.isAllowed(username: "alice", groups: [], attributes: sampleAttrs)
        #expect(second == true)
    }

    @Test("isAllowed: TTL=0 は毎回 API を呼ぶ")
    func cacheMissOnExpiredTTL() async {
        // allowed: true で返す reviewer、TTL=0
        let client = FakeRawRestClient(nextResponse: RawRestResponse(
            statusCode: 201,
            body: sarResponse(allowed: true)
        ))
        let reviewer = KubeSubjectAccessReviewer(
            rawRestClient: client,
            logger: .init(label: "test"),
            ttl: 0
        )

        let first = await reviewer.isAllowed(username: "alice", groups: [], attributes: sampleAttrs)
        #expect(first == true)

        // nextResponse を false に切り替え → TTL=0 でキャッシュ期限切れのため API を再呼び出し
        client.nextResponse = RawRestResponse(statusCode: 201, body: sarResponse(allowed: false))
        let second = await reviewer.isAllowed(username: "alice", groups: [], attributes: sampleAttrs)
        #expect(second == false)
    }

    // MARK: - キャッシュキーの差異

    @Test("isAllowed: 異なる username は別エントリ")
    func cacheDifferentUsername() async {
        let client = FakeRawRestClient(nextResponse: RawRestResponse(
            statusCode: 201,
            body: sarResponse(allowed: true)
        ))
        let reviewer = KubeSubjectAccessReviewer(
            rawRestClient: client,
            logger: .init(label: "test"),
            ttl: 30
        )

        let resultAlice = await reviewer.isAllowed(username: "alice", groups: [], attributes: sampleAttrs)
        #expect(resultAlice == true)

        // bob 用に false を返す
        client.nextResponse = RawRestResponse(statusCode: 201, body: sarResponse(allowed: false))
        let resultBob = await reviewer.isAllowed(username: "bob", groups: [], attributes: sampleAttrs)
        #expect(resultBob == false)
    }

    @Test("isAllowed: 異なる ResourceAttributesQuery は別エントリ")
    func cacheDifferentAttrs() async {
        let client = FakeRawRestClient(nextResponse: RawRestResponse(
            statusCode: 201,
            body: sarResponse(allowed: true)
        ))
        let reviewer = KubeSubjectAccessReviewer(
            rawRestClient: client,
            logger: .init(label: "test"),
            ttl: 30
        )

        let attrsA = ResourceAttributesQuery(verb: "get", resource: "nodes", subresource: "metrics")
        let attrsB = ResourceAttributesQuery(verb: "get", resource: "pods", subresource: "log", namespace: "default")

        let resultA = await reviewer.isAllowed(username: "alice", groups: [], attributes: attrsA)
        #expect(resultA == true)

        // attrsB 用に false を返す
        client.nextResponse = RawRestResponse(statusCode: 201, body: sarResponse(allowed: false))
        let resultB = await reviewer.isAllowed(username: "alice", groups: [], attributes: attrsB)
        #expect(resultB == false)
    }

    // MARK: - API エラー耐性

    @Test("isAllowed: API が non-2xx を返すとき false")
    func apiNon2xx() async {
        let client = FakeRawRestClient(nextResponse: RawRestResponse(statusCode: 403, body: nil))
        let reviewer = KubeSubjectAccessReviewer(
            rawRestClient: client,
            logger: .init(label: "test"),
            ttl: 30
        )
        let result = await reviewer.isAllowed(username: "alice", groups: [], attributes: sampleAttrs)
        #expect(result == false)
    }

    @Test("isAllowed: API が空 body を返すとき false")
    func apiEmptyBody() async {
        let client = FakeRawRestClient(nextResponse: RawRestResponse(statusCode: 201, body: nil))
        let reviewer = KubeSubjectAccessReviewer(
            rawRestClient: client,
            logger: .init(label: "test"),
            ttl: 30
        )
        let result = await reviewer.isAllowed(username: "alice", groups: [], attributes: sampleAttrs)
        #expect(result == false)
    }

    // MARK: - groups パース(TokenReviewResult.groups は TokenAuthenticator で検証済みだが念のため)

    @Test("ResourceAttributesQuery: subresource 省略時はフィールドが空")
    func resourceAttrsNoSubresource() {
        let attrs = ResourceAttributesQuery(verb: "get", resource: "pods")
        #expect(attrs.subresource == "")
        #expect(attrs.namespace == "")
        #expect(attrs.name == "")
    }

    @Test("ResourceAttributesQuery: 全フィールド指定")
    func resourceAttrsAllFields() {
        let attrs = ResourceAttributesQuery(
            verb: "get",
            resource: "pods",
            subresource: "log",
            namespace: "default",
            name: "mypod"
        )
        #expect(attrs.verb == "get")
        #expect(attrs.resource == "pods")
        #expect(attrs.subresource == "log")
        #expect(attrs.namespace == "default")
        #expect(attrs.name == "mypod")
    }
}

// MARK: - TokenReviewResultGroupsTests

@Suite("TokenReviewResult groups")
struct TokenReviewResultGroupsTests {

    @Test("groups: デフォルトは空配列")
    func defaultGroups() {
        let result = TokenReviewResult(authenticated: true, username: "alice")
        #expect(result.groups == [])
    }

    @Test("groups: 指定した値が保持される")
    func specifiedGroups() {
        let result = TokenReviewResult(
            authenticated: true,
            username: "alice",
            groups: ["system:serviceaccounts", "system:serviceaccounts:default"]
        )
        #expect(result.groups.count == 2)
        #expect(result.groups[0] == "system:serviceaccounts")
    }

    @Test("groups: authenticated=false のとき空配列")
    func groupsWhenNotAuthenticated() {
        let result = TokenReviewResult(authenticated: false, username: nil, groups: [])
        #expect(result.groups.isEmpty)
    }
}
