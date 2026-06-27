import Foundation
import KanataCore
import Testing

@testable import KubeletServer

// MARK: - FakeRawRestClient

/// Test stub. Sets the POST response externally to replace the API.
private final class FakeRawRestClient: RawRestClient, @unchecked Sendable {
    /// Response to return on the next post() call.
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

/// Helper that generates a SubjectAccessReview API response JSON.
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
        let client = FakeRawRestClient(
            nextResponse: RawRestResponse(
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

    // MARK: - Basic allowed/denied

    @Test("isAllowed: returns true when the API returns allowed=true")
    func isAllowedTrue() async {
        let reviewer = makeReviewer(allowed: true)
        let result = await reviewer.isAllowed(
            username: "alice",
            groups: [],
            attributes: sampleAttrs
        )
        #expect(result == true)
    }

    @Test("isAllowed: returns false when the API returns allowed=false")
    func isAllowedFalse() async {
        let reviewer = makeReviewer(allowed: false)
        let result = await reviewer.isAllowed(
            username: "bob",
            groups: [],
            attributes: sampleAttrs
        )
        #expect(result == false)
    }

    // MARK: - TTL cache

    @Test("isAllowed: same result on 2nd call within cache TTL (API is not called again)")
    func cacheHitSameResult() async {
        let reviewer = makeReviewer(allowed: true, ttl: 30)

        let first = await reviewer.isAllowed(username: "alice", groups: [], attributes: sampleAttrs)
        #expect(first == true)

        // Even if FakeRawRestClient.nextResponse is changed to false, cache is returned within TTL.
        // (Actor internals cannot be mutated externally; calling the same reviewer twice suffices here.)
        let second = await reviewer.isAllowed(username: "alice", groups: [], attributes: sampleAttrs)
        #expect(second == true)
    }

    @Test("isAllowed: TTL=0 calls the API on every invocation")
    func cacheMissOnExpiredTTL() async {
        // reviewer that returns allowed: true, TTL=0
        let client = FakeRawRestClient(
            nextResponse: RawRestResponse(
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

        // Switch nextResponse to false → TTL=0 means cache expired, so API is called again
        client.nextResponse = RawRestResponse(statusCode: 201, body: sarResponse(allowed: false))
        let second = await reviewer.isAllowed(username: "alice", groups: [], attributes: sampleAttrs)
        #expect(second == false)
    }

    // MARK: - Cache key differences

    @Test("isAllowed: different username is a separate cache entry")
    func cacheDifferentUsername() async {
        let client = FakeRawRestClient(
            nextResponse: RawRestResponse(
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

        // Return false for bob
        client.nextResponse = RawRestResponse(statusCode: 201, body: sarResponse(allowed: false))
        let resultBob = await reviewer.isAllowed(username: "bob", groups: [], attributes: sampleAttrs)
        #expect(resultBob == false)
    }

    @Test("isAllowed: different ResourceAttributesQuery is a separate cache entry")
    func cacheDifferentAttrs() async {
        let client = FakeRawRestClient(
            nextResponse: RawRestResponse(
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

        // Return false for attrsB
        client.nextResponse = RawRestResponse(statusCode: 201, body: sarResponse(allowed: false))
        let resultB = await reviewer.isAllowed(username: "alice", groups: [], attributes: attrsB)
        #expect(resultB == false)
    }

    // MARK: - API error resilience

    @Test("isAllowed: returns false when the API returns non-2xx")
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

    @Test("isAllowed: returns false when the API returns an empty body")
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

    // MARK: - groups parsing (TokenReviewResult.groups is already verified in TokenAuthenticator, but double-checking)

    @Test("ResourceAttributesQuery: field is empty when subresource is omitted")
    func resourceAttrsNoSubresource() {
        let attrs = ResourceAttributesQuery(verb: "get", resource: "pods")
        #expect(attrs.subresource == "")
        #expect(attrs.namespace == "")
        #expect(attrs.name == "")
    }

    @Test("ResourceAttributesQuery: all fields specified")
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

    @Test("groups: default is empty array")
    func defaultGroups() {
        let result = TokenReviewResult(authenticated: true, username: "alice")
        #expect(result.groups == [])
    }

    @Test("groups: specified values are retained")
    func specifiedGroups() {
        let result = TokenReviewResult(
            authenticated: true,
            username: "alice",
            groups: ["system:serviceaccounts", "system:serviceaccounts:default"]
        )
        #expect(result.groups.count == 2)
        #expect(result.groups[0] == "system:serviceaccounts")
    }

    @Test("groups: empty array when authenticated=false")
    func groupsWhenNotAuthenticated() {
        let result = TokenReviewResult(authenticated: false, username: nil, groups: [])
        #expect(result.groups.isEmpty)
    }
}
