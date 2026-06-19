// NetdXPC — kanata-netd と pod-shim の間の XPC プロトコル定義。
//
// 通信方式:
//   本番: launchd Mach service (io.kanata.netd) — xpc_connection_create_mach_service
//   テスト: anonymous XPC connection — kanata-netd が server を作成し endpoint をファイルに書く。
//            クライアントは xpc_connection_create_from_endpoint で接続する。
//
// プロトコル:
//   route "getNetworkBlob":
//     request: { "route": "getNetworkBlob" }
//     response: { "networkBlob": <xpc_object_t from vmnet_network_copy_serialization> }
//
// apple/container の流儀に従い、blob は生の xpc_object_t のまま
// xpc_dictionary_set_value / xpc_dictionary_get_value で転送する。
// byte 列に分解すると L2 共有メタデータが失われる (ADR-0008)。

import Foundation
import XPC

/// kanata-netd XPC Mach service 名 (launchd 本番用)。
@available(*, deprecated, message: "Use ClusterPaths.netdServiceName / NetdClient(serviceName:) for per-cluster naming")
public let netdServiceName = "io.kanata.netd"

/// XPC メッセージのルートキー。
public let netdRouteKey = "com.kanata.netd.route"

/// getNetworkBlob ルート名。
public let netdRouteGetBlob = "getNetworkBlob"

/// レスポンスに blob を埋め込むキー。
public let netdBlobKey = "com.kanata.netd.networkBlob"

/// エラーを埋め込むキー。
public let netdErrorKey = "com.kanata.netd.error"

/// レスポンスに vmnet が実際に割り当てた subnet (x.x.x.0) を埋め込むキー (M14: subnet 自動整合)。
public let netdSubnetKey = "com.kanata.netd.subnet"

/// レスポンスに subnet マスク (x.x.x.x) を埋め込むキー (M14: subnet 自動整合)。
public let netdMaskKey = "com.kanata.netd.mask"

/// レスポンスに host gateway IP (実サブネットの .1) を埋め込むキー (Z: 実サブネット採用)。
public let netdGatewayKey = "com.kanata.netd.gateway"

/// テスト用: kanata-netd が ready を通知するファイルパス。
public let netdReadyFilePath = "/tmp/kanata-netd-ready"

// MARK: - XpcObjectBox

/// xpc_object_t (non-Sendable) を Swift Concurrency の送信境界を越えて扱うための Box。
/// XPC オブジェクトのスレッド安全性は呼び出し側が保証する。
public final class XpcObjectBox: @unchecked Sendable {
    public nonisolated(unsafe) let value: xpc_object_t
    public init(_ value: xpc_object_t) { self.value = value }
}

// MARK: - XpcConnectionBox

/// xpc_connection_t を @unchecked Sendable として扱うための Box。
public final class XpcConnectionBox: @unchecked Sendable {
    public nonisolated(unsafe) let value: xpc_connection_t
    public init(_ value: xpc_connection_t) { self.value = value }
}

// MARK: - NetdServer

/// kanata-netd の XPC サーバー側ユーティリティ。
/// anonymous XPC server を作成し、endpoint を取得して外部に公開する。
public final class NetdServer: Sendable {
    private nonisolated(unsafe) let serverConn: xpc_connection_t
    public nonisolated(unsafe) let endpoint: xpc_endpoint_t

    public init() {
        let conn = xpc_connection_create(nil, nil)
        self.serverConn = conn
        self.endpoint = xpc_endpoint_create(conn)
    }

    deinit {
        xpc_connection_cancel(serverConn)
    }

    /// サーバーを起動してメッセージを処理する (blocking)。
    /// `blobBox` は vmnet_network_copy_serialization の結果を XpcObjectBox でラップしたもの。
    /// `subnet`/`mask`/`gateway` は vmnet が実際に割り当てた値 (Z: 実サブネット採用)。nil なら付与しない。
    public func listen(blobBox: XpcObjectBox, subnet: String? = nil, mask: String? = nil, gateway: String? = nil) async {
        let connections = AsyncStream<xpc_connection_t> { cont in
            xpc_connection_set_event_handler(serverConn) { obj in
                switch xpc_get_type(obj) {
                case XPC_TYPE_CONNECTION:
                    nonisolated(unsafe) let conn = obj as xpc_connection_t
                    cont.yield(conn)
                case XPC_TYPE_ERROR:
                    cont.finish()
                default:
                    break
                }
            }
            xpc_connection_activate(serverConn)
        }

        await withTaskGroup(of: Void.self) { group in
            for await conn in connections {
                nonisolated(unsafe) let clientConn = conn
                group.addTask {
                    await Self.handleClient(conn: clientConn, blobBox: blobBox, subnet: subnet, mask: mask, gateway: gateway)
                }
            }
        }
    }

    private static func handleClient(conn: xpc_connection_t, blobBox: XpcObjectBox,
                                     subnet: String?, mask: String?, gateway: String?) async {
        let messages = AsyncStream<xpc_object_t> { cont in
            xpc_connection_set_event_handler(conn) { obj in
                switch xpc_get_type(obj) {
                case XPC_TYPE_DICTIONARY:
                    nonisolated(unsafe) let msg = obj
                    cont.yield(msg)
                case XPC_TYPE_ERROR:
                    cont.finish()
                default:
                    break
                }
            }
            xpc_connection_activate(conn)
        }

        for await msg in messages {
            let route = xpc_dictionary_get_string(msg, netdRouteKey)
                .map { String(cString: $0) }

            guard route == netdRouteGetBlob else {
                let reply = xpc_dictionary_create_reply(msg)!
                xpc_dictionary_set_string(reply, netdErrorKey, "unknown route")
                xpc_connection_send_message(conn, reply)
                continue
            }

            let reply = xpc_dictionary_create_reply(msg)!
            // apple/container の流儀: raw xpc_object_t のまま set_value で埋め込む
            xpc_dictionary_set_value(reply, netdBlobKey, blobBox.value)
            if let subnet { xpc_dictionary_set_string(reply, netdSubnetKey, subnet) }
            if let mask { xpc_dictionary_set_string(reply, netdMaskKey, mask) }
            if let gateway { xpc_dictionary_set_string(reply, netdGatewayKey, gateway) }
            xpc_connection_send_message(conn, reply)
        }
    }
}

// MARK: - NetdClient

/// kanata-netd へ接続して vmnet blob を受け取るクライアント。
///
/// 接続方法:
///   1. anonymous endpoint モード: init(endpoint:) — kanata-netd が作成した xpc_endpoint_t
///   2. launchd Mach service モード: init() — netdServiceName を使う (本番)
public final class NetdClient: Sendable {

    private nonisolated(unsafe) let connection: xpc_connection_t

    /// anonymous endpoint モード (テスト用)。
    public init(endpoint: xpc_endpoint_t) {
        let conn = xpc_connection_create_from_endpoint(endpoint)
        xpc_connection_set_event_handler(conn) { _ in }
        xpc_connection_activate(conn)
        self.connection = conn
    }

    /// launchd Mach service モード (本番)。
    @available(*, deprecated, renamed: "init(serviceName:)")
    public init() {
        // 後方互換のため deprecated 定数を直接参照する。
        // 内部使用なので警告を抑制する。
        let name = "io.kanata.netd"
        let conn = xpc_connection_create_mach_service(name, nil, 0)
        xpc_connection_set_event_handler(conn) { _ in }
        xpc_connection_activate(conn)
        self.connection = conn
    }

    /// launchd Mach service モード (per-cluster 本番)。
    /// `serviceName` は `ClusterPaths.netdServiceName` から渡す。
    public init(serviceName: String) {
        let conn = xpc_connection_create_mach_service(serviceName, nil, 0)
        xpc_connection_set_event_handler(conn) { _ in }
        xpc_connection_activate(conn)
        self.connection = conn
    }

    deinit {
        xpc_connection_cancel(connection)
    }

    /// netd から vmnet blob と実 subnet 情報を受け取る。
    /// `blob.value` (xpc_object_t) は vmnet_network_create_with_serialization に直接渡すこと。
    /// `subnet`/`mask` は vmnet が実際に割り当てた値 (M14: subnet 自動整合)。
    /// 旧 netd と通信する場合は subnet/mask が nil になる(後方互換)。
    public func getNetworkBlob() async throws -> NetdNetworkInfo {
        let request = xpc_dictionary_create_empty()
        xpc_dictionary_set_string(request, netdRouteKey, netdRouteGetBlob)

        let info: NetdNetworkInfo = try await withCheckedThrowingContinuation { cont in
            nonisolated(unsafe) let conn = connection
            xpc_connection_send_message_with_reply(conn, request, nil) { reply in
                switch xpc_get_type(reply) {
                case XPC_TYPE_ERROR:
                    let desc = xpc_dictionary_get_string(reply, XPC_ERROR_KEY_DESCRIPTION)
                        .map { String(cString: $0) } ?? "unknown XPC error"
                    cont.resume(throwing: NetdXPCError.connectionError(desc))
                case XPC_TYPE_DICTIONARY:
                    if let errMsg = xpc_dictionary_get_string(reply, netdErrorKey) {
                        cont.resume(throwing: NetdXPCError.serverError(String(cString: errMsg)))
                        return
                    }
                    guard let blob = xpc_dictionary_get_value(reply, netdBlobKey) else {
                        cont.resume(throwing: NetdXPCError.missingBlob)
                        return
                    }
                    let subnet = xpc_dictionary_get_string(reply, netdSubnetKey).map { String(cString: $0) }
                    let mask = xpc_dictionary_get_string(reply, netdMaskKey).map { String(cString: $0) }
                    let gateway = xpc_dictionary_get_string(reply, netdGatewayKey).map { String(cString: $0) }
                    // blob (xpc_object_t) を XpcObjectBox で wrap して Sendable 境界を越える
                    cont.resume(returning: NetdNetworkInfo(blob: XpcObjectBox(blob), subnet: subnet, mask: mask, gateway: gateway))
                default:
                    cont.resume(throwing: NetdXPCError.unexpectedReply)
                }
            }
        }
        return info
    }
}

// MARK: - NetdNetworkInfo

/// netd から受け取った vmnet ネットワーク情報。
public struct NetdNetworkInfo: Sendable {
    /// vmnet シリアライズ blob (xpc_object_t)。
    public let blob: XpcObjectBox
    /// vmnet が実際に割り当てた subnet (x.x.x.0)。旧 netd では nil。
    public let subnet: String?
    /// subnet マスク (x.x.x.x)。旧 netd では nil。
    public let mask: String?
    /// host 側 gateway IP (実サブネットの .1 = vmnet bridge)。旧 netd では nil。
    public let gateway: String?

    public init(blob: XpcObjectBox, subnet: String?, mask: String?, gateway: String? = nil) {
        self.blob = blob
        self.subnet = subnet
        self.mask = mask
        self.gateway = gateway
    }
}

// MARK: - NetdXPCError

public enum NetdXPCError: Error, CustomStringConvertible {
    case connectionError(String)
    case serverError(String)
    case missingBlob
    case unexpectedReply

    public var description: String {
        switch self {
        case .connectionError(let msg): return "XPC connection error: \(msg)"
        case .serverError(let msg): return "netd server error: \(msg)"
        case .missingBlob: return "response missing networkBlob"
        case .unexpectedReply: return "unexpected XPC reply type"
        }
    }
}
