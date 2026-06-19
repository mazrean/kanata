// Sources/ClusterManager/SubnetAllocator.swift
//
// 192.168.100.0/24 〜 192.168.199.0/24 の範囲でサブネットを排他的に割り当てる。
// kubelet ポート (10250〜10349) の割り当ても同一ファイルで管理する。
// 呼び出し側 (ClusterRegistry actor) が使用済み集合を収集して渡す純粋関数。

/// 192.168.<N>.0/24 形式のサブネットを N=100〜199 の範囲から割り当てる。
/// ClusterRegistry に依存せず、使用済み集合を受け取って純粋に最小空き値を決定する。
public struct SubnetAllocator: Sendable {

    /// 使用中サブネット ("192.168.<N>.0" 形式) の集合をもとに、
    /// 次の空きサブネットを返す。N の走査範囲は 100〜199。
    ///
    /// - Parameter usedSubnets: 登録済みクラスタの subnet 文字列の集合。
    /// - Returns: "192.168.<N>.0" 形式の最小空きサブネット文字列。
    /// - Throws: `SubnetExhaustedError` — N=100〜199 がすべて使用中の場合。
    public static func allocate(usedSubnets: Set<String>) throws -> String {
        for n in 100...199 {
            let candidate = "192.168.\(n).0"
            if !usedSubnets.contains(candidate) {
                return candidate
            }
        }
        throw SubnetExhaustedError(
            description: "all subnets in 192.168.100.0/24–192.168.199.0/24 are in use (100 clusters maximum)"
        )
    }

    /// サブネット文字列を使用中集合から除去する。
    ///
    /// 実際の解放は ClusterRegistry から該当クラスタが消えた時点で自動的に反映されるため、
    /// このメソッドは主にテスト用途。
    ///
    /// - Parameters:
    ///   - subnet: 解放するサブネット文字列 (例: "192.168.105.0")。
    ///   - usedSubnets: 更新対象の使用中集合。
    public static func free(subnet: String, from usedSubnets: inout Set<String>) {
        usedSubnets.remove(subnet)
    }
}

/// `SubnetAllocator.allocate(usedSubnets:)` が空き領域を見つけられなかった場合に throw されるエラー。
public struct SubnetExhaustedError: Error, CustomStringConvertible {
    public let description: String

    public init(description: String) {
        self.description = description
    }
}

// MARK: - KubeletPortAllocator

/// kubelet HTTPS ポートを 10250〜10349 の範囲から割り当てる。
/// ClusterRegistry に依存せず、使用済み集合を受け取って純粋に最小空き値を決定する。
public struct KubeletPortAllocator: Sendable {

    /// 使用中ポートの集合をもとに、次の空きポートを返す。走査範囲は 10250〜10349。
    ///
    /// - Parameter usedPorts: 登録済みクラスタの kubeletPort 値の集合。
    /// - Returns: 最小空きポート番号。
    /// - Throws: `PortExhaustedError` — 10250〜10349 がすべて使用中の場合。
    public static func allocate(usedPorts: Set<Int>) throws -> Int {
        for port in 10250...10349 {
            if !usedPorts.contains(port) {
                return port
            }
        }
        throw PortExhaustedError(
            description: "all kubelet ports in 10250–10349 are in use (100 clusters maximum)"
        )
    }
}

/// `KubeletPortAllocator.allocate(usedPorts:)` が空きポートを見つけられなかった場合に throw されるエラー。
public struct PortExhaustedError: Error, CustomStringConvertible {
    public let description: String

    public init(description: String) {
        self.description = description
    }
}
