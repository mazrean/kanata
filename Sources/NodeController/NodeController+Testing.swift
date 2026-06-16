import Foundation
import KanataCore
import Logging
import SwiftkubeModel

// テストから @testable import NodeController で呼べる internal ヘルパー。
// プロダクションコードには影響しない。
extension NodeController {
    /// ensureNode の internal ラッパー (テスト用)
    func ensureNodeForTest() async throws -> core.v1.Node {
        try await ensureNode()
    }

    /// buildNodeStatusBody の internal ラッパー (テスト用)
    func buildNodeStatusBodyForTest(
        ready: Bool,
        node: core.v1.Node,
        resourceVersion: String
    ) throws -> Data {
        try buildNodeStatusBody(ready: ready, node: node, resourceVersion: resourceVersion)
    }

    /// ensureLease の internal ラッパー (テスト用)
    func ensureLeaseForTest() async throws {
        try await ensureLease()
    }

    /// renewLease の internal ラッパー (テスト用)
    func renewLeaseForTest() async throws {
        try await renewLease()
    }
}

// MARK: - テスト専用ファクトリ

/// rawRestClient を省略できるテスト用ファクトリ。
/// nil を渡すと NoopRawRestClient を使う。
func makeNodeControllerForTest(
    config: KanataConfig,
    nodeClient: any K8sNodeClient,
    leaseClient: any K8sLeaseClient,
    rawRestClient: (any RawRestClient)? = nil,
    logger: Logger = Logger(label: "test")
) -> NodeController {
    NodeController(
        config: config,
        nodeClient: nodeClient,
        leaseClient: leaseClient,
        rawRestClient: rawRestClient ?? NoopRawRestClient(),
        logger: logger
    )
}

// MARK: - NoopRawRestClient

/// テスト用の何もしない RawRestClient。200 OK を返すだけ。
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
