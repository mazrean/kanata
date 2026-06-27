import AsyncHTTPClient
import Foundation
import Logging
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import SwiftkubeClient

// MARK: - RawRestResponse

/// The minimal response surface returned by `RawRestClient`.
///
/// Callers inspect `statusCode` and decode `body` themselves; this keeps the
/// protocol free from any model library dependency.
public struct RawRestResponse: Sendable {
    public let statusCode: Int
    /// Raw body bytes, or `nil` when the server returned an empty body.
    public let body: Data?

    public init(statusCode: Int, body: Data?) {
        self.statusCode = statusCode
        self.body = body
    }
}

// MARK: - RawRestClient (protocol)
//
// This is the single public interface for raw Kubernetes API access.
// k8s-track's NodeController depends on this protocol for declaredFeatures PUT
// and any other raw-JSON requests that SwiftkubeModel cannot represent.
//
// Minimal surface: GET / PUT / POST / PATCH.
// `path` is always relative to the API server base URL,
// e.g. "/api/v1/nodes/mynode/status".

public protocol RawRestClient: Sendable {
    /// Perform a GET request.
    func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse

    /// Perform a PUT request with a raw JSON body.
    func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse

    /// Perform a POST request with a raw JSON body.
    func post(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse

    /// Perform a PATCH request with a raw JSON body.
    ///
    /// Set `Content-Type` appropriately in `headers`, e.g.:
    ///   `("Content-Type", "application/strategic-merge-patch+json")`
    func patch(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse
}

// MARK: - Convenience overloads (headers default to empty)

extension RawRestClient {
    public func get(path: String) async throws -> RawRestResponse {
        try await get(path: path, headers: [])
    }

    public func put(path: String, body: Data) async throws -> RawRestResponse {
        try await put(path: path, body: body, headers: [])
    }

    public func post(path: String, body: Data) async throws -> RawRestResponse {
        try await post(path: path, body: body, headers: [])
    }

    /// Strategic-merge-patch convenience.
    public func patch(path: String, body: Data) async throws -> RawRestResponse {
        try await patch(
            path: path,
            body: body,
            headers: [("Content-Type", "application/strategic-merge-patch+json")]
        )
    }
}

// MARK: - KubernetesRawRestClient

/// Production implementation backed by `AsyncHTTPClient`.
///
/// TLS and authentication are extracted from a `KubernetesClientConfig`
/// produced by SwiftkubeClient's kubeconfig loader — we never duplicate
/// kubeconfig parsing.
public final class KubernetesRawRestClient: RawRestClient {

    private let baseURL: URL
    private let httpClient: HTTPClient
    private let eventLoopGroup: MultiThreadedEventLoopGroup
    private let authentication: KubernetesClientAuthentication
    private let logger: Logger

    /// Creates a client from a SwiftkubeClient `KubernetesClientConfig`.
    public init(
        config: KubernetesClientConfig,
        logger: Logger = Logger(label: "kanata.rest")
    ) throws {
        self.baseURL = config.masterURL
        self.authentication = config.authentication
        self.logger = logger

        var tlsConfig = TLSConfiguration.makeClientConfiguration()
        tlsConfig.certificateVerification =
            config.insecureSkipTLSVerify
            ? .none
            : .fullVerification
        if let trustRoots = config.trustRoots {
            tlsConfig.trustRoots = trustRoots
        }
        if case .x509(let cert, let key) = config.authentication {
            tlsConfig.certificateChain = [.certificate(cert)]
            tlsConfig.privateKey = .privateKey(key)
        }

        let httpConfig = HTTPClient.Configuration(
            tlsConfiguration: tlsConfig,
            redirectConfiguration: config.redirectConfiguration,
            timeout: config.timeout
        )
        // x509 client certificates are not supported by Network.framework, so we force
        // MultiThreadedEventLoopGroup (BSD sockets backend). The certificateChain setter causes
        // a fatal error in Network.framework mode, so MTELG is always used.
        let elg = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.eventLoopGroup = elg
        self.httpClient = HTTPClient(eventLoopGroupProvider: .shared(elg), configuration: httpConfig)
    }

    deinit {
        try? httpClient.syncShutdown()
        try? eventLoopGroup.syncShutdownGracefully()
    }

    // MARK: RawRestClient conformance

    public func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
        let req = try buildRequest(method: .GET, path: path, body: nil, extraHeaders: headers)
        return try await execute(req)
    }

    public func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        let req = try buildRequest(method: .PUT, path: path, body: body, extraHeaders: headers)
        return try await execute(req)
    }

    public func post(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        let req = try buildRequest(method: .POST, path: path, body: body, extraHeaders: headers)
        return try await execute(req)
    }

    public func patch(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        let req = try buildRequest(method: .PATCH, path: path, body: body, extraHeaders: headers)
        return try await execute(req)
    }

    // MARK: Private

    private func authorizationHeaderValue() -> String? {
        switch authentication {
        case .basicAuth(username: let username, password: let password):
            return HTTPClient.Authorization.basic(username: username, password: password).headerValue
        case .bearer(token: let token):
            return HTTPClient.Authorization.bearer(tokens: token).headerValue
        case .tokenFile(source: let src):
            guard let token = src.token() else { return nil }
            return HTTPClient.Authorization.bearer(tokens: token).headerValue
        case .x509:
            // Mutual TLS — no Authorization header needed.
            return nil
        }
    }

    private func buildRequest(
        method: HTTPMethod,
        path: String,
        body: Data?,
        extraHeaders: [(String, String)]
    ) throws -> HTTPClientRequest {
        let base = baseURL.absoluteString
        let urlString =
            base.hasSuffix("/")
            ? base + path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            : base + path
        var req = HTTPClientRequest(url: urlString)
        req.method = method

        req.headers.add(name: "Accept", value: "application/json")
        if body != nil {
            req.headers.add(name: "Content-Type", value: "application/json")
        }
        if let authValue = authorizationHeaderValue() {
            req.headers.add(name: "Authorization", value: authValue)
        }
        for (name, value) in extraHeaders {
            req.headers.replaceOrAdd(name: name, value: value)
        }
        if let body {
            req.body = .bytes(ByteBuffer(data: body))
        }

        logger.debug("RawRestClient \(method) \(urlString)")
        return req
    }

    private func execute(_ request: HTTPClientRequest) async throws -> RawRestResponse {
        let response = try await httpClient.execute(request, timeout: .seconds(30))
        var buffer = try await response.body.collect(upTo: 10 * 1024 * 1024)
        let bytes = buffer.readBytes(length: buffer.readableBytes) ?? []
        let data = bytes.isEmpty ? nil : Data(bytes)
        return RawRestResponse(statusCode: Int(response.status.code), body: data)
    }
}
