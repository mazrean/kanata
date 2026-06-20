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
// Containerization(apple/container)の流儀 (VmnetNetwork.swift 忠実再現):
//   1. vmnet_network_configuration_disable_dhcp を必ず呼ぶ
//   2. set_ipv4_subnet には **gateway アドレス (.1)** と mask を渡す
//      (ネットワークアドレス .0 を渡すのは誤り — host bridge inet が出なくなる)
//   3. vmnet_network_get_ipv4_subnet 読み戻し → s_addr & mask で .0 を計算
//   4. gateway = .0 + 1
//   5. vmnet_network_copy_serialization で raw xpc_object_t を取得
//   6. xpc_dictionary_set_value で blob を **そのまま** レスポンスに埋め込む
//   7. このプロセス自体は VM を一切起動しない (ownership 専任)
//
// ADR-0008 ゲート: spike-xpc-gate (anonymous XPC 同一プロセス内) で実証済み
//                  本番 kanata-netd は launchd Mach service として動作

import ArgumentParser
import Darwin
import Foundation
import Logging
import NetdXPC
import VmnetSupport
import XPC
import vmnet

@main
@available(macOS 26.0, *)
struct KanataNetd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "kanata-netd",
        abstract: "kanata ネットワークオーナープロセス — vmnet blob を XPC サービス経由で配布する"
    )

    @Option(help: "vmnet サブネット (x.x.x.0 形式、hint として set_ipv4_subnet の gateway(.1) 計算に使用)")
    var subnet: String = "192.168.200.0"

    @Option(help: "サブネットマスク")
    var mask: String = "255.255.255.0"

    @Option(help: "launchd にアドバタイズする Mach service 名 (デフォルト: io.kanata.netd、後方互換)")
    var netdService: String = "io.kanata.netd"

    mutating func run() async throws {
        bootstrapLogging()
        let logger = Logger(label: "kanata-netd")

        logger.info("[kanata-netd] 起動", metadata: [
            "hint_subnet": .string(subnet),
            "hint_mask": .string(mask),
        ])

        // vmnet ネットワーク作成 (VmnetSupport.VmnetNetworkOwner = 旧 createNetwork の抽出先)
        let owner: VmnetNetworkOwner
        do {
            owner = try VmnetNetworkOwner.create(subnet: subnet, mask: mask)
        } catch {
            logger.error("[kanata-netd] vmnet network 作成失敗: \(error)")
            throw ExitCode.failure
        }
        let networkRef = owner.ref
        logger.info("[kanata-netd] vmnet ネットワーク作成済み", metadata: [
            "actual_subnet": .string(owner.actualSubnet),
            "actual_mask": .string(owner.actualMask),
            "actual_gateway": .string(owner.actualGateway),
        ])

        let actualSubnet = owner.actualSubnet
        let actualMask = owner.actualMask
        let actualGateway = owner.actualGateway

        // vmnet blob をシリアライズ (raw xpc_object_t)
        var serStatus: vmnet_return_t = .VMNET_FAILURE
        guard let rawBlob = vmnet_network_copy_serialization(networkRef, &serStatus),
              serStatus == .VMNET_SUCCESS else {
            logger.error("[kanata-netd] vmnet_network_copy_serialization 失敗: \(serStatus)")
            throw ExitCode.failure
        }
        logger.info("[kanata-netd] blob シリアライズ完了")
        let blobBox = XpcObjectBox(rawBlob)

        // SIGTERM / SIGINT graceful 解放
        // VmnetNetworkOwner.release() が @_silgen_name("CFRelease") + 二重解放ガードを内包する。
        // signal(SIG*, SIG_IGN) で default disposition(即終了)を先に無効化してから
        // DispatchSource でハンドラを登録する。
        let capturedOwner = owner
        let signalLogger = logger

        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sigtermSource.setEventHandler {
            signalLogger.info("[kanata-netd] SIGTERM 受信 → vmnet 解放 → 終了")
            capturedOwner.release()
            Darwin.exit(0)
        }
        sigtermSource.activate()

        let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigintSource.setEventHandler {
            signalLogger.info("[kanata-netd] SIGINT 受信 → vmnet 解放 → 終了")
            capturedOwner.release()
            Darwin.exit(0)
        }
        sigintSource.activate()

        // 本番モード: launchd Mach service
        logger.info("[kanata-netd] launchd Mach service モードで XPC サーバー起動: \(netdService)")
        try await runMachServiceServer(serviceName: netdService, blobBox: blobBox, subnet: actualSubnet, mask: actualMask, gateway: actualGateway, logger: logger)

        // owner (networkRef 所有) と rawBlob を生存させる
        _ = owner
        _ = networkRef
        _ = rawBlob
    }
}

// MARK: - 本番モード: launchd Mach service サーバー

@available(macOS 26.0, *)
private func runMachServiceServer(serviceName: String, blobBox: XpcObjectBox, subnet: String, mask: String, gateway: String, logger: Logger) async throws {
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

    await withTaskGroup(of: Void.self) { group in
        for await conn in connections {
            nonisolated(unsafe) let clientConn = conn
            group.addTask {
                await handleClient(conn: clientConn, blobBox: blobBox, subnet: subnet, mask: mask, gateway: gateway, logger: logger)
            }
        }
    }
}

// MARK: - クライアント接続ハンドラー

@available(macOS 26.0, *)
private func handleClient(conn: xpc_connection_t, blobBox: XpcObjectBox, subnet: String, mask: String, gateway: String, logger: Logger) async {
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

        logger.debug("[kanata-netd] getNetworkBlob リクエスト受信 → blob + subnet + gateway 送信")
        let reply = xpc_dictionary_create_reply(msg)!
        xpc_dictionary_set_value(reply, netdBlobKey, blobBox.value)
        xpc_dictionary_set_string(reply, netdSubnetKey, subnet)
        xpc_dictionary_set_string(reply, netdMaskKey, mask)
        xpc_dictionary_set_string(reply, netdGatewayKey, gateway)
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
