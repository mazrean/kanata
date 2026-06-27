import Foundation
import KanataCore
import Logging
import Testing

@testable import PodController

// MARK: - FakeRawRestClientForToken

/// A Fake dedicated to TokenRequest. Receives POSTs and returns token responses.
final class FakeRawRestClientForToken: RawRestClient, @unchecked Sendable {
    var tokenRequestPaths: [String] = []
    var tokenRequestBodies: [Data] = []
    var tokenToReturn: String = "fake-token"
    var expiresAt: String = "2099-01-01T00:00:00Z"
    var shouldFail: Bool = false

    func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }

    func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }

    func post(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        tokenRequestPaths.append(path)
        tokenRequestBodies.append(body)
        if shouldFail {
            return RawRestResponse(statusCode: 403, body: Data("Forbidden".utf8))
        }
        let responseJSON = """
            {
                "apiVersion": "authentication.k8s.io/v1",
                "kind": "TokenRequest",
                "status": {
                    "token": "\(tokenToReturn)",
                    "expirationTimestamp": "\(expiresAt)"
                }
            }
            """
        return RawRestResponse(statusCode: 201, body: responseJSON.data(using: .utf8))
    }

    func patch(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }
}

// MARK: - TokenManagerTests

@Suite("TokenManager")
struct TokenManagerTests {

    // MARK: Request body construction

    @Test("TokenRequest POST path is correct")
    func testTokenRequestPath() async throws {
        let rc = FakeRawRestClientForToken()
        let manager = TokenManager(
            namespace: "mynamespace",
            serviceAccountName: "mysa",
            podName: "mypod",
            podUID: "uid-abc",
            audiences: ["kubernetes.io"],
            expirationSeconds: 3600,
            rawRestClient: rc,
            logger: Logger(label: "test")
        )

        let task = Task { await manager.run { _ in } }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if !rc.tokenRequestPaths.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()

        #expect(rc.tokenRequestPaths.first == "/api/v1/namespaces/mynamespace/serviceaccounts/mysa/token")
    }

    @Test("TokenRequest body contains audiences, expirationSeconds, and boundObjectRef")
    func testTokenRequestBodyStructure() async throws {
        let rc = FakeRawRestClientForToken()
        let manager = TokenManager(
            namespace: "default",
            serviceAccountName: "test-sa",
            podName: "test-pod",
            podUID: "pod-uid-123",
            audiences: ["kubernetes.io", "vault"],
            expirationSeconds: 7200,
            rawRestClient: rc,
            logger: Logger(label: "test")
        )

        let task = Task { await manager.run { _ in } }
        let deadline = ContinuousClock().now + .seconds(30)
        while ContinuousClock().now < deadline {
            if !rc.tokenRequestBodies.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()

        // Validate the first request body (for audience: "kubernetes.io")
        #expect(!rc.tokenRequestBodies.isEmpty)
        let body = try #require(JSONSerialization.jsonObject(with: rc.tokenRequestBodies[0]) as? [String: Any])
        #expect((body["kind"] as? String) == "TokenRequest")
        let spec = body["spec"] as? [String: Any]
        #expect(spec != nil)
        let audiences = spec?["audiences"] as? [String]
        #expect(audiences?.first == "kubernetes.io")
        #expect((spec?["expirationSeconds"] as? Int) == 7200)
        let boundRef = spec?["boundObjectRef"] as? [String: Any]
        #expect((boundRef?["kind"] as? String) == "Pod")
        #expect((boundRef?["name"] as? String) == "test-pod")
        #expect((boundRef?["uid"] as? String) == "pod-uid-123")
    }

    // MARK: Token delivery

    @Test("run() passes the token to the onRefresh callback")
    func testTokenDelivered() async throws {
        let rc = FakeRawRestClientForToken()
        rc.tokenToReturn = "eyJhbGciOiJSUzI1NiJ9.fakepayload.fakesig"
        let manager = TokenManager(
            namespace: "default",
            serviceAccountName: "sa",
            podName: "pod",
            podUID: "uid",
            audiences: ["kubernetes.io"],
            expirationSeconds: 3600,
            rawRestClient: rc,
            logger: Logger(label: "test")
        )

        var receivedTokens: [String: String] = [:]
        let (stream, continuation) = AsyncStream<[String: String]>.makeStream()
        let task = Task {
            await manager.run { tokens in
                continuation.yield(tokens)
            }
        }

        for await tokens in stream {
            receivedTokens = tokens
            break
        }
        task.cancel()

        #expect(receivedTokens["kubernetes.io"] == "eyJhbGciOiJSUzI1NiJ9.fakepayload.fakesig")
    }

    // MARK: Behavior on API error

    @Test("currentTokens() remains empty on API 403 error")
    func testAPIErrorNoTokenSet() async throws {
        let rc = FakeRawRestClientForToken()
        rc.shouldFail = true
        let manager = TokenManager(
            namespace: "default",
            serviceAccountName: "sa",
            podName: "pod",
            podUID: "uid",
            audiences: ["kubernetes.io"],
            expirationSeconds: 3600,
            rawRestClient: rc,
            logger: Logger(label: "test")
        )

        let task = Task { await manager.run { _ in } }
        // Wait briefly (retry after error sleeps 30s, so only 1 attempt is made first)
        try await Task.sleep(for: .seconds(5))
        task.cancel()

        // Token should remain empty due to error
        let tokens = await manager.currentTokens()
        #expect(tokens.isEmpty)
    }

    // MARK: Multiple audiences

    @Test("POSTs to each of multiple audiences")
    func testMultipleAudiences() async throws {
        let rc = FakeRawRestClientForToken()
        let manager = TokenManager(
            namespace: "default",
            serviceAccountName: "sa",
            podName: "pod",
            podUID: "uid",
            audiences: ["kubernetes.io", "vault.cluster"],
            expirationSeconds: 3600,
            rawRestClient: rc,
            logger: Logger(label: "test")
        )

        var receivedTokens: [String: String] = [:]
        let (stream, continuation) = AsyncStream<[String: String]>.makeStream()
        let task = Task {
            await manager.run { tokens in
                continuation.yield(tokens)
            }
        }

        for await tokens in stream {
            receivedTokens = tokens
            break
        }
        task.cancel()

        // Should have POSTed for 2 audiences
        #expect(rc.tokenRequestPaths.count == 2)
        // Each should have returned a token
        #expect(receivedTokens["kubernetes.io"] != nil)
        #expect(receivedTokens["vault.cluster"] != nil)
    }

    // MARK: NodeRestriction support (M12): empty string audience sentinel

    @Test("when audience is empty string (sentinel), TokenRequest body omits the audiences field")
    func testEmptyAudienceOmitsAudiencesField() async throws {
        let rc = FakeRawRestClientForToken()
        let manager = TokenManager(
            namespace: "default",
            serviceAccountName: "sa",
            podName: "pod",
            podUID: "uid-xyz",
            audiences: [""],  // sentinel: use default audience to bypass NodeRestriction
            expirationSeconds: 3600,
            rawRestClient: rc,
            logger: Logger(label: "test")
        )

        var receivedTokens: [String: String] = [:]
        let stream = AsyncStream<[String: String]> { cont in
            Task {
                await manager.run { tokens in
                    cont.yield(tokens)
                }
                cont.finish()
            }
        }
        let task = Task { for await _ in stream {} }
        for await tokens in stream {
            receivedTokens = tokens
            break
        }
        task.cancel()

        // POST should be called once
        #expect(rc.tokenRequestBodies.count == 1)
        let body = try #require(rc.tokenRequestBodies.first)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let spec = try #require(json["spec"] as? [String: Any])

        // audiences field should be omitted (NodeRestriction bypass)
        #expect(spec["audiences"] == nil, "audiences field should be omitted when audience is empty string")

        // expirationSeconds and boundObjectRef should be present
        #expect(spec["expirationSeconds"] != nil, "expirationSeconds should be present")
        #expect(spec["boundObjectRef"] != nil, "boundObjectRef should be present")

        // Token should be stored under the "" sentinel key (matches Resolver's key)
        #expect(receivedTokens[""] != nil, "token should be stored under empty string key")
    }

    @Test("when audience is explicitly specified, TokenRequest body includes the audiences field")
    func testExplicitAudienceIncludesAudiencesField() async throws {
        let rc = FakeRawRestClientForToken()
        let manager = TokenManager(
            namespace: "default",
            serviceAccountName: "sa",
            podName: "pod",
            podUID: "uid-xyz",
            audiences: ["vault"],
            expirationSeconds: 3600,
            rawRestClient: rc,
            logger: Logger(label: "test")
        )

        let stream = AsyncStream<[String: String]> { cont in
            Task {
                await manager.run { tokens in
                    cont.yield(tokens)
                }
                cont.finish()
            }
        }
        let task = Task { for await _ in stream {} }
        for await _ in stream { break }
        task.cancel()

        let body = try #require(rc.tokenRequestBodies.first)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let spec = try #require(json["spec"] as? [String: Any])

        // When audience is explicit, audiences field should be present
        let audiences = spec["audiences"] as? [String]
        #expect(audiences == ["vault"], "audiences field should be present when audience is explicitly specified")
    }
}
