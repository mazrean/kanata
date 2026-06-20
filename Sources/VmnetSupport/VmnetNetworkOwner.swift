// VmnetSupport — vmnet network 所有の再利用可能ライブラリ層 (M23 Stage A)
//
// 由来: kanata-netd/main.swift の createNetwork / read-back / CFRelease graceful 解放を
// 抽出したもの。netd プロセスはこの型を使う薄い main に縮退する。
//
// 狙い: ADR-0022 統合案で run-node プロセス自身が vmnet network を 1 つ所有し、
// 同一 ref に当該クラスタ全 pod の NATNetworkInterface(reference:) をぶら下げられるよう、
// 「network を作って所有し、最後に 1 度だけ CFRelease で返す」責務をプロセス非依存に切り出す。
//
// Containerization(apple/container) VmnetNetwork.swift 流儀の忠実再現:
//   1. vmnet_network_configuration_disable_dhcp を必ず呼ぶ
//   2. set_ipv4_subnet には gateway アドレス (.1) と mask を渡す
//      (ネットワークアドレス .0 を渡すと host bridge inet が出なくなる)
//   3. vmnet_network_get_ipv4_subnet 読み戻し → s_addr & mask で .0 を計算
//   4. gateway = .0 + 1

import Darwin
import Foundation
import vmnet

// vmnet_network_ref は CF_BRIDGED_TYPE アノテーション無しの struct vmnet_network * なので
// Swift の ARC 管理外。vmnet.h "Use CFRelease() to release the network object" に従い
// C シンボルを直接引き出して解放する。
@_silgen_name("CFRelease")
private func _cfRelease(_ cf: UnsafeRawPointer)

/// vmnet_network_ref を Sendable 境界を越えて運ぶためのラッパー。
///
/// `ref` は CF 自動管理外の raw ポインタなので ARC で追跡されない。複数 Task から
/// 同時破棄しないことは呼び出し側の責務。`VmnetNetworkOwner` 経由で生成・解放するのが基本。
public final class VmnetRefBox: @unchecked Sendable {
    public nonisolated(unsafe) let ref: vmnet_network_ref
    public init(_ ref: vmnet_network_ref) { self.ref = ref }
}

/// vmnet network 作成エラー。`vmnet_return_t` を素直に運ぶ。
public struct VmnetError: Error, CustomStringConvertible {
    public let message: String
    public let status: vmnet_return_t?
    public init(_ message: String, status: vmnet_return_t? = nil) {
        self.message = message
        self.status = status
    }
    public var description: String {
        if let status { return "\(message) (status=\(status))" }
        return message
    }
}

/// vmnet network を `vmnet_network_create` で作成・所有し、graceful に解放する型。
///
/// 1 インスタンス = 1 `vmnet_network_ref` = vmnet 予約 1。同一 ref を N 個の
/// `NATNetworkInterface(reference:)` に共有しても予約は 1 のまま (spike-m23-vmnet-census で実証)。
///
/// 解放は `release()` を呼ぶか deinit に任せる。二重解放はフラグでガードする。
/// SIGTERM ハンドラ等から呼ぶときは VM を先に停止してから `release()` すること
/// (VM → network の順序厳守)。
@available(macOS 26.0, *)
public final class VmnetNetworkOwner: @unchecked Sendable {
    /// 所有する vmnet_network_ref。NATNetworkInterface(reference:) に渡す。
    public nonisolated(unsafe) let ref: vmnet_network_ref
    /// vmnet が実際に割り当てたネットワークアドレス (.0、read-back 由来)。
    public let actualSubnet: String
    /// 実際のサブネットマスク。
    public let actualMask: String
    /// host bridge に付与される gateway IP (= actualSubnet の .1)。
    public let actualGateway: String

    private let lock = NSLock()
    private var released = false

    private init(ref: vmnet_network_ref, actualSubnet: String, actualMask: String, actualGateway: String) {
        self.ref = ref
        self.actualSubnet = actualSubnet
        self.actualMask = actualMask
        self.actualGateway = actualGateway
    }

    /// `VmnetRefBox` を生成する。注入経路 (PodHost) に ref を渡すのに使う。
    public func makeRefBox() -> VmnetRefBox { VmnetRefBox(ref) }

    /// vmnet network を新規作成して所有する。
    ///
    /// - Parameters:
    ///   - subnet: hint subnet (x.x.x.0 形式)。第4オクテットを 1 に変換して
    ///             set_ipv4_subnet の gateway に渡す。
    ///   - mask: サブネットマスク (例 255.255.255.0)。
    /// - Returns: 作成された network を所有する `VmnetNetworkOwner`。
    public static func create(subnet: String, mask: String) throws -> VmnetNetworkOwner {
        var configStatus: vmnet_return_t = .VMNET_FAILURE
        guard let config = vmnet_network_configuration_create(.VMNET_SHARED_MODE, &configStatus),
              configStatus == .VMNET_SUCCESS else {
            throw VmnetError("vmnet_network_configuration_create failed", status: configStatus)
        }

        // apple/container 必須: disable_dhcp
        vmnet_network_configuration_disable_dhcp(config)

        // gateway アドレス (.1) と mask を set_ipv4_subnet に渡す。
        var gatewayAddr = in_addr()
        var maskAddr = in_addr()
        let gatewayStr = subnetToGateway(subnet)
        guard inet_pton(AF_INET, gatewayStr, &gatewayAddr) == 1 else {
            throw VmnetError("inet_pton failed: gateway=\(gatewayStr)")
        }
        guard inet_pton(AF_INET, mask, &maskAddr) == 1 else {
            throw VmnetError("inet_pton failed: mask=\(mask)")
        }
        let subnetResult = vmnet_network_configuration_set_ipv4_subnet(config, &gatewayAddr, &maskAddr)
        guard subnetResult == .VMNET_SUCCESS else {
            throw VmnetError("vmnet_network_configuration_set_ipv4_subnet failed", status: subnetResult)
        }

        var netStatus: vmnet_return_t = .VMNET_FAILURE
        guard let networkRef = vmnet_network_create(config, &netStatus), netStatus == .VMNET_SUCCESS else {
            throw VmnetError("vmnet_network_create failed", status: netStatus)
        }

        let (actualSubnet, actualMask, actualGateway) = readBack(networkRef)
        return VmnetNetworkOwner(ref: networkRef, actualSubnet: actualSubnet,
                                 actualMask: actualMask, actualGateway: actualGateway)
    }

    /// vmnet が実際に割り当てた subnet/mask を read-back し、ネットワークアドレス (.0) と
    /// gateway (.1) を確定する。Containerization getSubnetV4 と同形。
    public static func readBack(_ networkRef: vmnet_network_ref) -> (subnet: String, mask: String, gateway: String) {
        var rawSubnet = in_addr()
        var rawMask = in_addr()
        vmnet_network_get_ipv4_subnet(networkRef, &rawSubnet, &rawMask)

        let subnetU32 = UInt32(bigEndian: rawSubnet.s_addr)
        let maskU32   = UInt32(bigEndian: rawMask.s_addr)
        let networkU32 = subnetU32 & maskU32   // ネットワークアドレス (.0)
        let gatewayU32 = networkU32 + 1         // gateway (.1)

        return (u32ToIPString(networkU32), u32ToIPString(maskU32), u32ToIPString(gatewayU32))
    }

    /// vmnet_network_ref を 1 度だけ CFRelease で解放する (二重解放ガード付き)。
    /// VM を先に停止してから呼ぶこと。
    public func release() {
        let shouldRelease: Bool = lock.withLock {
            if released { return false }
            released = true
            return true
        }
        guard shouldRelease else { return }
        _cfRelease(UnsafeRawPointer(ref))
    }

    deinit {
        // 明示 release() されていなければここで解放する。
        let shouldRelease: Bool = lock.withLock {
            if released { return false }
            released = true
            return true
        }
        if shouldRelease {
            _cfRelease(UnsafeRawPointer(ref))
        }
    }

    /// 候補 subnet が vmnet kernel で使用可能か非破壊 probe する。
    ///
    /// `vmnet_network_create` を1回試行し、成功かつ read-back 一致なら即 release(予約を残さない)して `true`。
    /// create 失敗(VMNET_FAILURE=使用中) or read-back 不一致(kernel が別 subnet を割当=hint 使用中)なら `false`。
    ///
    /// - Parameters:
    ///   - subnet: 確認対象のネットワークアドレス (x.x.x.0 形式)。
    ///   - mask: サブネットマスク (例: "255.255.255.0")。
    /// - Returns: subnet が利用可能なら `true`、kernel に leak 済みまたは使用中なら `false`。
    public static func isSubnetAvailable(subnet: String, mask: String = "255.255.255.0") -> Bool {
        guard let owner = try? create(subnet: subnet, mask: mask) else {
            // vmnet_network_create 失敗 = 使用中
            return false
        }
        // read-back で実際に割り当てられた subnet を確認する。
        // hint が使用中の場合 kernel は別 subnet を割り当てる(不一致)。
        let available = owner.actualSubnet == subnet
        // 成功・不一致いずれでも必ず release して予約を残さない。
        owner.release()
        return available
    }
}

// MARK: - IP helpers

/// hint subnet (x.x.x.0) の第4オクテットを 1 に変換して gateway アドレスを返す。
public func subnetToGateway(_ subnet: String) -> String {
    let octets = subnet.components(separatedBy: ".")
    guard octets.count == 4 else { return subnet }
    return "\(octets[0]).\(octets[1]).\(octets[2]).1"
}

/// UInt32 (ホストバイトオーダー) を "x.x.x.x" 形式の文字列に変換する。
public func u32ToIPString(_ value: UInt32) -> String {
    var addr = in_addr(s_addr: value.bigEndian)
    var buf = [UInt8](repeating: 0, count: Int(INET_ADDRSTRLEN))
    inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN))
    let end = buf.firstIndex(of: 0) ?? buf.endIndex
    return String(decoding: buf[..<end], as: UTF8.self)
}
