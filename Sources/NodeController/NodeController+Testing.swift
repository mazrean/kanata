import Foundation
import KanataCore
import Logging
import SwiftkubeModel

// Internal helpers callable from tests via @testable import NodeController.
// Has no effect on production code.
extension NodeController {
    /// Internal wrapper for ensureNode (test use only)
    func ensureNodeForTest() async throws -> core.v1.Node {
        try await ensureNode()
    }

    /// Internal wrapper for ensureLease (test use only)
    func ensureLeaseForTest() async throws {
        try await ensureLease()
    }

    /// Internal wrapper for renewLease (test use only)
    func renewLeaseForTest() async throws {
        try await renewLease()
    }
}

// MARK: - Test-only factory

/// Test factory that allows rawRestClient to be omitted.
/// Passes nil to use NoopRawRestClient.
func makeNodeControllerForTest(
    config: KanataConfig,
    nodeClient: any K8sNodeClient,
    leaseClient: any K8sLeaseClient,
    rawRestClient: (any RawRestClient)? = nil,
    logger: Logger = Logger(label: "test"),
    isControlPlane: Bool = false,
    applyControlPlaneTaint: Bool = false
) -> NodeController {
    NodeController(
        config: config,
        nodeClient: nodeClient,
        leaseClient: leaseClient,
        rawRestClient: rawRestClient ?? NoopRawRestClient(),
        logger: logger,
        isControlPlane: isControlPlane,
        applyControlPlaneTaint: applyControlPlaneTaint
    )
}

// MARK: - NoopRawRestClient

/// A no-op RawRestClient for tests. Always returns 200 OK.
struct NoopRawRestClient: RawRestClient {
    func get(path: String, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }

    func put(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }

    func post(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }

    func patch(path: String, body: Data, headers: [(String, String)]) async throws -> RawRestResponse {
        RawRestResponse(statusCode: 200, body: nil)
    }
}
