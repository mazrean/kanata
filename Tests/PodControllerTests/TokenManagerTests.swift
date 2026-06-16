import Foundation
import KanataCore
import Logging
import Testing

@testable import PodController

// MARK: - FakeRawRestClientForToken

/// TokenRequest 専用の Fake。POST を受けてトークンレスポンスを返す。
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
            return RawRestResponse(statusCode: 403, body: "Forbidden".data(using: .utf8))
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

    // MARK: リクエストボディ構築

    @Test("TokenRequest POST パスが正しい")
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
        // 最初の発行を待つ
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()

        #expect(rc.tokenRequestPaths.first ==
            "/api/v1/namespaces/mynamespace/serviceaccounts/mysa/token")
    }

    @Test("TokenRequest リクエストボディに audiences・expirationSeconds・boundObjectRef が含まれる")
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
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()

        // 最初のリクエストボディを検証 (audience: "kubernetes.io" の分)
        #expect(!rc.tokenRequestBodies.isEmpty)
        let body = try JSONSerialization.jsonObject(with: rc.tokenRequestBodies[0]) as! [String: Any]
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

    // MARK: トークン受信

    @Test("run() が onRefresh コールバックにトークンを渡す")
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

        for await t in stream {
            receivedTokens = t
            break
        }
        task.cancel()

        #expect(receivedTokens["kubernetes.io"] == "eyJhbGciOiJSUzI1NiJ9.fakepayload.fakesig")
    }

    // MARK: API エラー時の挙動

    @Test("API 403 エラー時に currentTokens() は空のまま")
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
        // 少し待つ (エラー後リトライは 30s スリープするのでまず 1 回だけ試みる)
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()

        // エラーのためトークンは空のまま
        let tokens = await manager.currentTokens()
        #expect(tokens.isEmpty)
    }

    // MARK: 複数 audience

    @Test("複数 audience それぞれに POST する")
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

        for await t in stream {
            receivedTokens = t
            break
        }
        task.cancel()

        // 2 つの audience 分 POST された
        #expect(rc.tokenRequestPaths.count == 2)
        // それぞれ token が返されている
        #expect(receivedTokens["kubernetes.io"] != nil)
        #expect(receivedTokens["vault.cluster"] != nil)
    }

    // MARK: NodeRestriction 対応(M12): audience 空文字 sentinel

    @Test("audience が空文字(sentinel)のとき TokenRequest body に audiences フィールドを含まない")
    func testEmptyAudienceOmitsAudiencesField() async throws {
        let rc = FakeRawRestClientForToken()
        let manager = TokenManager(
            namespace: "default",
            serviceAccountName: "sa",
            podName: "pod",
            podUID: "uid-xyz",
            audiences: [""],  // sentinel: NodeRestriction 回避のためデフォルト audience を使う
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
        for await t in stream {
            receivedTokens = t
            break
        }
        task.cancel()

        // POST が 1 回呼ばれること
        #expect(rc.tokenRequestBodies.count == 1)
        let body = try #require(rc.tokenRequestBodies.first)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let spec = try #require(json["spec"] as? [String: Any])

        // audiences フィールドが省略されていること(NodeRestriction 回避)
        #expect(spec["audiences"] == nil, "audience 空文字のとき audiences フィールドは省略される")

        // expirationSeconds と boundObjectRef は含まれること
        #expect(spec["expirationSeconds"] != nil, "expirationSeconds は含まれること")
        #expect(spec["boundObjectRef"] != nil, "boundObjectRef は含まれること")

        // sentinel "" キーでトークンが格納されること(Resolver とのキー一致)
        #expect(receivedTokens[""] != nil, "空文字キーでトークンが格納されること")
    }

    @Test("audience が明示されているとき TokenRequest body に audiences フィールドを含む")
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

        // 明示 audience のとき audiences フィールドが含まれること
        let audiences = spec["audiences"] as? [String]
        #expect(audiences == ["vault"], "明示 audience のとき audiences フィールドが含まれること")
    }
}
