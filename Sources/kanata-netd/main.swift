// kanata-netd — vmnet ネットワークオーナープロセス。
//
// 責務:
//   - VMNET_SHARED_MODE でネットワークを作成し、所有し続ける
//   - XPC サービスとして vmnet blob を配布する (pod-shim が NATNetworkInterface を作成)
//
// 起動モード:
//   本番: launchd Mach service (io.kanata.netd) として起動
//         → xpc_connection_create_mach_service(LISTENER) で待機
//
// apple/container ReservedVmnetNetwork の流儀:
//   1. vmnet_network_configuration_disable_dhcp を必ず呼ぶ
//   2. vmnet_network_copy_serialization で raw xpc_object_t を取得
//   3. xpc_dictionary_set_value で blob を **そのまま** レスポンスに埋め込む
//   4. このプロセス自体は VM を一切起動しない (ownership 専任)
//
// ADR-0008 ゲート: spike-xpc-gate (anonymous XPC 同一プロセス内) で実証済み
//                  本番 kanata-netd は launchd Mach service として動作

import ArgumentParser
import Foundation
import Logging
import NetdXPC
import XPC
import vmnet

@main
@available(macOS 26.0, *)
struct KanataNetd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "kanata-netd",
        abstract: "kanata ネットワークオーナープロセス — vmnet blob を XPC サービス経由で配布する"
    )

    @Option(help: "vmnet サブネット (x.x.x.0 形式)")
    var subnet: String = "192.168.200.0"

    @Option(help: "サブネットマスク")
    var mask: String = "255.255.255.0"

    @Option(help: "launchd にアドバタイズする Mach service 名 (デフォルト: io.kanata.netd、後方互換)")
    var netdService: String = "io.kanata.netd"

    mutating func run() async throws {
        bootstrapLogging()
        let logger = Logger(label: "kanata-netd")

        logger.info("[kanata-netd] 起動", metadata: [
            "subnet": .string(subnet),
            "mask": .string(mask),
        ])

        // vmnet ネットワーク作成
        let created = try createNetwork(subnet: subnet, mask: mask, logger: logger)
        let networkRef = created.ref
        logger.info("[kanata-netd] vmnet ネットワーク作成済み")

        // M14: subnet 自動整合 — vmnet が実際に割り当てた subnet を read-back する。
        // 要求した subnet が既存ルートと衝突する等で vmnet が別 subnet を返すことがあるため、
        // 以後は実体 (created.actualSubnet) を権威として配布する。
        if created.actualSubnet != subnet || created.actualMask != mask {
            logger.warning("[kanata-netd] 要求 subnet と実割り当てが不一致 — 実体に整合する", metadata: [
                "requested_subnet": .string(subnet),
                "requested_mask": .string(mask),
                "actual_subnet": .string(created.actualSubnet),
                "actual_mask": .string(created.actualMask),
            ])
        } else {
            logger.info("[kanata-netd] 実 subnet を確認", metadata: [
                "subnet": .string(created.actualSubnet),
                "mask": .string(created.actualMask),
            ])
        }
        let actualSubnet = created.actualSubnet
        let actualMask = created.actualMask

        // vmnet blob をシリアライズ (raw xpc_object_t)
        var serStatus: vmnet_return_t = .VMNET_FAILURE
        guard let rawBlob = vmnet_network_copy_serialization(networkRef, &serStatus),
              serStatus == .VMNET_SUCCESS else {
            logger.error("[kanata-netd] vmnet_network_copy_serialization 失敗: \(serStatus)")
            throw ExitCode.failure
        }
        logger.info("[kanata-netd] blob シリアライズ完了")
        let blobBox = XpcObjectBox(rawBlob)

        // 本番モード: launchd Mach service
        logger.info("[kanata-netd] launchd Mach service モードで XPC サーバー起動: \(netdService)")
        try await runMachServiceServer(serviceName: netdService, blobBox: blobBox, subnet: actualSubnet, mask: actualMask, logger: logger)

        // networkRef と rawBlob を生存させる
        _ = networkRef
        _ = rawBlob
    }
}

// MARK: - vmnet ネットワーク作成

/// vmnet ネットワーク作成結果。`actualSubnet`/`actualMask` は vmnet が実際に割り当てた値。
@available(macOS 26.0, *)
private struct CreatedNetwork {
    let ref: vmnet_network_ref
    let actualSubnet: String
    let actualMask: String
}

@available(macOS 26.0, *)
private func createNetwork(subnet: String, mask: String, logger: Logger) throws -> CreatedNetwork {
    var configStatus: vmnet_return_t = .VMNET_FAILURE
    guard let config = vmnet_network_configuration_create(.VMNET_SHARED_MODE, &configStatus),
          configStatus == .VMNET_SUCCESS else {
        logger.error("vmnet_network_configuration_create 失敗: \(configStatus)")
        throw ExitCode.failure
    }

    // apple/container 必須: disable_dhcp
    vmnet_network_configuration_disable_dhcp(config)

    var subnetAddr = in_addr()
    var maskAddr = in_addr()
    withUnsafeMutablePointer(to: &subnetAddr) { ptr in _ = inet_aton(subnet, ptr) }
    withUnsafeMutablePointer(to: &maskAddr) { ptr in _ = inet_aton(mask, ptr) }

    let subnetResult = withUnsafePointer(to: subnetAddr) { sa in
        withUnsafePointer(to: maskAddr) { ma in
            vmnet_network_configuration_set_ipv4_subnet(config, sa, ma)
        }
    }
    guard subnetResult == .VMNET_SUCCESS else {
        logger.error("vmnet_network_configuration_set_ipv4_subnet 失敗: \(subnetResult)")
        throw ExitCode.failure
    }

    var netStatus: vmnet_return_t = .VMNET_FAILURE
    guard let networkRef = vmnet_network_create(config, &netStatus), netStatus == .VMNET_SUCCESS else {
        logger.error("vmnet_network_create 失敗: \(netStatus)")
        throw ExitCode.failure
    }

    // M14: 作成済みネットワークから実際に割り当てられた subnet/mask を読み戻す。
    var actualSubnetAddr = in_addr()
    var actualMaskAddr = in_addr()
    vmnet_network_get_ipv4_subnet(networkRef, &actualSubnetAddr, &actualMaskAddr)
    let actualSubnet = String(cString: inet_ntoa(actualSubnetAddr))
    let actualMask = String(cString: inet_ntoa(actualMaskAddr))

    return CreatedNetwork(ref: networkRef, actualSubnet: actualSubnet, actualMask: actualMask)
}

// MARK: - 本番モード: launchd Mach service サーバー

@available(macOS 26.0, *)
private func runMachServiceServer(serviceName: String, blobBox: XpcObjectBox, subnet: String, mask: String, logger: Logger) async throws {
    let listener = xpc_connection_create_mach_service(
        serviceName,
        nil,
        UInt64(XPC_CONNECTION_MACH_SERVICE_LISTENER)
    )

    logger.info("[kanata-netd] Mach service リスナー起動: \(serviceName)")

    let connections = AsyncStream<xpc_connection_t> { cont in
        xpc_connection_set_event_handler(listener) { obj in
            switch xpc_get_type(obj) {
            case XPC_TYPE_CONNECTION:
                nonisolated(unsafe) let conn = obj as xpc_connection_t
                cont.yield(conn)
            case XPC_TYPE_ERROR:
                let desc = xpc_dictionary_get_string(obj, XPC_ERROR_KEY_DESCRIPTION)
                    .map { String(cString: $0) } ?? "?"
                logger.error("[kanata-netd] listener error: \(desc)")
                cont.finish()
            default:
                break
            }
        }
        xpc_connection_activate(listener)
    }

    try await withThrowingTaskGroup(of: Void.self) { group in
        for await conn in connections {
            nonisolated(unsafe) let clientConn = conn
            group.addTask {
                await handleClient(conn: clientConn, blobBox: blobBox, subnet: subnet, mask: mask, logger: logger)
            }
        }
    }
}

// MARK: - クライアント接続ハンドラー

@available(macOS 26.0, *)
private func handleClient(conn: xpc_connection_t, blobBox: XpcObjectBox, subnet: String, mask: String, logger: Logger) async {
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
            logger.warning("[kanata-netd] 不明なルート: \(route ?? "(nil)")")
            let reply = xpc_dictionary_create_reply(msg)!
            xpc_dictionary_set_string(reply, netdErrorKey, "unknown route")
            xpc_connection_send_message(conn, reply)
            continue
        }

        logger.debug("[kanata-netd] getNetworkBlob リクエスト受信 → blob + subnet 送信")
        let reply = xpc_dictionary_create_reply(msg)!
        xpc_dictionary_set_value(reply, netdBlobKey, blobBox.value)
        xpc_dictionary_set_string(reply, netdSubnetKey, subnet)
        xpc_dictionary_set_string(reply, netdMaskKey, mask)
        xpc_connection_send_message(conn, reply)
        logger.debug("[kanata-netd] blob 送信完了")
    }
}

// MARK: - logging bootstrap

private func bootstrapLogging() {
    LoggingSystem.bootstrap { label in
        var h = StreamLogHandler.standardOutput(label: label)
        h.logLevel = .debug
        return h
    }
}
