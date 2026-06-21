// Sources/GatewayVM/VIPAllocator.swift
//
// LoadBalancer Service 用 VIP 採番器。
//
// VIP プールは podSubnet の末尾オクテットを start〜end に置換したアドレス列。
// 採番済み VIP の Set を管理し、二重採番を防ぐ。
//
// 使用側 (ServiceStatusReconciler) が actor コンテキスト内で呼ぶため、
// このクラス自体はロックを持たない純粋な値管理オブジェクト。
// actor 境界の外に晒さない前提で struct にしている。

import Foundation

// MARK: - VIPAllocator

/// LoadBalancer Service VIP の採番・解放を管理する struct。
///
/// ServiceStatusReconciler (actor) が内部で保持し、
/// その actor の排他制御に乗って操作する。スレッド安全性は呼び出し元が保証する。
public struct VIPAllocator {

    // MARK: - 内部状態

    /// プールとして使える IP のフル一覧 (start〜end の順)
    private let pool: [String]

    /// 現在採番済みの VIP セット
    private var allocated: Set<String> = []

    // MARK: - init

    /// - Parameters:
    ///   - subnet: サブネット文字列 ("192.168.<N>.0" 形式)。
    ///   - start:  末尾オクテットの開始値 (含む)。デフォルト 200。
    ///   - end:    末尾オクテットの終了値 (含む)。デフォルト 250。
    public init(subnet: String, start: Int = 200, end: Int = 250) {
        // ClusterPaths.loadBalancerVIPs と同じロジックをインライン化
        guard start <= end else {
            self.pool = []
            return
        }
        var parts = subnet.split(separator: ".").map(String.init)
        guard parts.count == 4 else {
            self.pool = []
            return
        }
        self.pool = (start...end).map { octet in
            parts[3] = "\(octet)"
            return parts.joined(separator: ".")
        }
    }

    // MARK: - Public API

    /// プールから未使用の VIP を1つ採番して返す。プールが枯渇したら nil。
    public mutating func allocate() -> String? {
        for vip in pool where !allocated.contains(vip) {
            allocated.insert(vip)
            return vip
        }
        return nil
    }

    /// 採番済み VIP を解放してプールに戻す。未採番の VIP に対して呼んでも no-op。
    public mutating func release(_ vip: String) {
        allocated.remove(vip)
    }

    /// VIP が採番済みかどうか確認する。
    public func isAllocated(_ vip: String) -> Bool {
        allocated.contains(vip)
    }

    /// 現在採番済みの VIP セットを返す。
    public var allocatedVIPs: Set<String> {
        allocated
    }
}
