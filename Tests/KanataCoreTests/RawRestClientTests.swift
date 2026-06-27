import Foundation
import Testing

@testable import KanataCore

// MARK: - MockRawRestClient

/// Test double that records every call and returns a preset response.
final class MockRawRestClient: RawRestClient, @unchecked Sendable {
    struct Call: Sendable {
        let method: String
        let path: String
        let body: Data?
        let headers: [(String, String)]
    }

    private let lock = NSLock()
    private(set) var calls: [Call] = []
    var stubbedResponse: RawRestResponse = RawRestResponse(statusCode: 200, body: nil)
    var stubbedError: Error? = nil

    func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
        try record(Call(method: "GET", path: path, body: nil, headers: headers))
    }

    func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        try record(Call(method: "PUT", path: path, body: body, headers: headers))
    }

    func post(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        try record(Call(method: "POST", path: path, body: body, headers: headers))
    }

    func patch(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        try record(Call(method: "PATCH", path: path, body: body, headers: headers))
    }

    private func record(_ call: Call) throws -> RawRestResponse {
        lock.lock()
        calls.append(call)
        lock.unlock()
        if let err = stubbedError { throw err }
        return stubbedResponse
    }
}

// MARK: - Tests

@Suite("RawRestClient")
struct RawRestClientTests {

    @Test("MockRawRestClient records GET call")
    func mockRecordsGet() async throws {
        let client = MockRawRestClient()
        let resp = try await client.get(path: "/api/v1/nodes")
        #expect(resp.statusCode == 200)
        #expect(client.calls.count == 1)
        #expect(client.calls[0].method == "GET")
        #expect(client.calls[0].path == "/api/v1/nodes")
    }

    @Test("MockRawRestClient records PUT call with body")
    func mockRecordsPut() async throws {
        let client = MockRawRestClient()
        let body = #"{"status":"ok"}"#.data(using: .utf8)!
        client.stubbedResponse = RawRestResponse(statusCode: 200, body: body)
        let resp = try await client.put(path: "/api/v1/nodes/n1/status", body: body)
        #expect(resp.statusCode == 200)
        #expect(client.calls.count == 1)
        #expect(client.calls[0].method == "PUT")
        #expect(client.calls[0].body == body)
    }

    @Test("MockRawRestClient records POST call")
    func mockRecordsPost() async throws {
        let client = MockRawRestClient()
        let body = #"{"kind":"Lease"}"#.data(using: .utf8)!
        _ = try await client.post(path: "/apis/coordination.k8s.io/v1/namespaces/kube-node-lease/leases", body: body)
        #expect(client.calls.count == 1)
        #expect(client.calls[0].method == "POST")
    }

    @Test("MockRawRestClient records PATCH call")
    func mockRecordsPatch() async throws {
        let client = MockRawRestClient()
        let body = #"{"metadata":{"labels":{"x":"y"}}}"#.data(using: .utf8)!
        _ = try await client.patch(path: "/api/v1/nodes/n1", body: body)
        #expect(client.calls.count == 1)
        #expect(client.calls[0].method == "PATCH")
    }

    @Test("Convenience patch overload sets strategic-merge-patch Content-Type")
    func patchDefaultContentType() async throws {
        let client = MockRawRestClient()
        let body = Data()
        _ = try await client.patch(path: "/api/v1/nodes/n1", body: body)
        let call = client.calls[0]
        let ct = call.headers.first(where: { $0.0 == "Content-Type" })?.1
        #expect(ct == "application/strategic-merge-patch+json")
    }

    @Test("MockRawRestClient propagates stubbed error")
    func mockPropagatesError() async {
        struct FakeError: Error {}
        let client = MockRawRestClient()
        client.stubbedError = FakeError()
        do {
            _ = try await client.get(path: "/healthz")
            Issue.record("Expected error to be thrown")
        } catch is FakeError {
            // expected
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("RawRestResponse exposes statusCode and body")
    func responseFields() {
        let body = "hello".data(using: .utf8)
        let r = RawRestResponse(statusCode: 404, body: body)
        #expect(r.statusCode == 404)
        #expect(r.body == body)
    }

    @Test("RawRestResponse body is nil for empty response")
    func emptyBody() {
        let r = RawRestResponse(statusCode: 204, body: nil)
        #expect(r.body == nil)
    }
}
