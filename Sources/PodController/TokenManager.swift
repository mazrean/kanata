// TokenManager — ServiceAccount token management (M3-b)
//
// Responsibilities:
//   - Obtain tokens by calling the TokenRequest API
//     (POST /api/v1/namespaces/{ns}/serviceaccounts/{name}/token) directly via RawRestClient.
//     SwiftkubeClient's tokenRequests API is not used because its implementation is broken.
//   - Provide tokens as files for projected volumes.
//   - Run a refresh loop at 80% of the token expiry time (following kubelet behavior).
//   - Stop gracefully on Task cancellation.
//
// Design principle (ADR-0004):
//   API resolution happens in kanata. The shim holds no tokens.
//   Tokens are written to disk (tmpfs is planned for a future iteration).
//
// Real-world validation (#20 acceptance criterion):
//   A token issued against a live kind cluster must be accepted by the API.

import Foundation
import KanataCore
import Logging

// MARK: - TokenRequest response type

private struct TokenRequestResponse: Decodable {
    struct Status: Decodable {
        let token: String
        let expirationTimestamp: String
    }
    let status: Status
}

// MARK: - TokenManager

/// Component that manages ServiceAccount token issuance and refresh.
///
/// Create one TokenManager per Pod and run `run()` as a background Task.
/// Cancel the Task when the Pod is deleted to stop the manager.
public actor TokenManager {
    private let namespace: String
    private let serviceAccountName: String
    private let podName: String
    private let podUID: String
    private let audiences: [String]
    private let expirationSeconds: Int64
    private let rawRestClient: any RawRestClient
    private let logger: Logger

    /// Most recent tokens (audience → token). Read by Resolver as saTokens.
    private var tokens: [String: String] = [:]

    /// Callback invoked when tokens are refreshed.
    /// Used by PodController to re-call the Resolver.
    private var onRefresh: (@Sendable ([String: String]) async -> Void)?

    public init(
        namespace: String,
        serviceAccountName: String,
        podName: String,
        podUID: String,
        audiences: [String] = [""],
        expirationSeconds: Int64 = 3600,
        rawRestClient: any RawRestClient,
        logger: Logger
    ) {
        self.namespace = namespace
        self.serviceAccountName = serviceAccountName
        self.podName = podName
        self.podUID = podUID
        self.audiences = audiences
        self.expirationSeconds = expirationSeconds
        self.rawRestClient = rawRestClient
        self.logger = logger
    }

    // MARK: - Public API

    /// Starts the TokenManager. Stops on task cancellation.
    ///
    /// - Parameter onRefresh: Callback invoked when a token is issued or refreshed.
    public func run(onRefresh: @escaping @Sendable ([String: String]) async -> Void) async {
        self.onRefresh = onRefresh
        while !Task.isCancelled {
            do {
                try await issueAndScheduleRefresh()
            } catch is CancellationError {
                break
            } catch {
                if Task.isCancelled { break }
                logger.warning("TokenManager: token issue failed, retry in 30s",
                               metadata: [
                                "ns": .string(namespace),
                                "sa": .string(serviceAccountName),
                                "error": .string("\(error)"),
                               ])
                try? await Task.sleep(for: .seconds(30))
            }
        }
        logger.debug("TokenManager: stopped",
                     metadata: ["ns": .string(namespace), "sa": .string(serviceAccountName)])
    }

    /// Returns the currently held tokens.
    public func currentTokens() -> [String: String] {
        tokens
    }

    // MARK: - Private

    /// Issues tokens and sleeps until the 80% refresh point of the expiry time.
    private func issueAndScheduleRefresh() async throws {
        let newTokens = try await issueTokens()
        tokens = newTokens
        let cb = onRefresh
        await cb?(newTokens)

        // Refresh timing: expirationSeconds * 0.8
        let sleepSeconds = Double(expirationSeconds) * 0.8
        logger.debug("TokenManager: next refresh in \(Int(sleepSeconds))s",
                     metadata: ["ns": .string(namespace), "sa": .string(serviceAccountName)])
        try await Task.sleep(for: .seconds(sleepSeconds))
    }

    /// Calls the TokenRequest API and returns a token per audience.
    private func issueTokens() async throws -> [String: String] {
        var result: [String: String] = [:]
        for audience in audiences {
            let token = try await issueToken(audience: audience)
            result[audience] = token
        }
        return result
    }

    /// POST /api/v1/namespaces/{ns}/serviceaccounts/{name}/token
    ///
    /// When audience is the empty string `""`, omit the `audiences` field from the TokenRequest body.
    /// The apiserver then applies --api-audiences (default: issuer URL) when `audiences` is omitted,
    /// bypassing the NodeRestriction constraint "requested audience ⊆ Pod volume declared audience".
    /// This handles Pods whose volume serviceAccountToken.audience is unspecified (None) (M12 fix).
    private func issueToken(audience: String) async throws -> String {
        let path = "/api/v1/namespaces/\(namespace)/serviceaccounts/\(serviceAccountName)/token"

        // When audience is the empty sentinel string, omit the audiences field entirely.
        // The apiserver applies the default api-audiences, so there is no mismatch
        // with the volume declaration.
        var spec: [String: Any] = [
            "expirationSeconds": expirationSeconds,
            "boundObjectRef": [
                "apiVersion": "v1",
                "kind": "Pod",
                "name": podName,
                "uid": podUID,
            ] as [String: Any],
        ]
        if !audience.isEmpty {
            spec["audiences"] = [audience]
        }

        let body: [String: Any] = [
            "apiVersion": "authentication.k8s.io/v1",
            "kind": "TokenRequest",
            "spec": spec,
        ]

        let bodyData = try JSONSerialization.data(withJSONObject: body)
        let response = try await rawRestClient.post(path: path, body: bodyData)

        guard (200..<300).contains(response.statusCode) else {
            let bodyStr = response.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            throw TokenManagerError.apiError(statusCode: response.statusCode, body: bodyStr)
        }

        guard let responseData = response.body else {
            throw TokenManagerError.emptyResponse
        }

        let decoded = try JSONDecoder().decode(TokenRequestResponse.self, from: responseData)
        logger.info("TokenManager: token issued",
                    metadata: [
                     "ns": .string(namespace),
                     "sa": .string(serviceAccountName),
                     "audience": .string(audience.isEmpty ? "(default)" : audience),
                     "expires": .string(decoded.status.expirationTimestamp),
                    ])
        return decoded.status.token
    }
}

// MARK: - TokenManagerError

public enum TokenManagerError: Error, CustomStringConvertible {
    case apiError(statusCode: Int, body: String)
    case emptyResponse

    public var description: String {
        switch self {
        case .apiError(let code, let body):
            return "TokenRequest API error HTTP \(code): \(body)"
        case .emptyResponse:
            return "TokenRequest API returned empty response"
        }
    }
}
