// Sources/ClusterManager/SubnetAllocator.swift
//
// 192.168.100.0/24 〜 192.168.199.0/24 の範囲でサブネットを排他的に割り当てる。
// kubelet ポート (10250〜10349) の割り当ても同一ファイルで管理する。
// 呼び出し側 (ClusterRegistry actor) が使用済み集合を収集して渡す純粋関数。

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// 192.168.<N>.0/24 形式のサブネットを N=100〜199 の範囲から割り当てる。
/// ClusterRegistry に依存せず、使用済み集合を受け取って純粋に最小空き値を決定する。
public struct SubnetAllocator: Sendable {

    /// 使用中サブネット ("192.168.<N>.0" 形式) の集合をもとに、
    /// 次の空きサブネットを返す。N の走査範囲は 100〜199。
    ///
    /// `isAvailable` クロージャを差し替えることで、OS/vmnet レベルの probe を注入できる。
    /// デフォルト実装は `{ _ in true }` (registry check のみ) であり、
    /// vmnet probe を行う場合は呼び出し側で `VmnetNetworkOwner.isSubnetAvailable` を渡す。
    ///
    /// - Parameters:
    ///   - usedSubnets: 登録済みクラスタの subnet 文字列の集合。
    ///   - isAvailable: subnet が OS/vmnet レベルで使用可能か判定するクロージャ。
    ///     デフォルトは常に `true` を返す(registry check のみ)。
    ///     テスト時は差し替えることで vmnet に依存しない検証が可能。
    /// - Returns: "192.168.<N>.0" 形式の最小空きサブネット文字列。
    /// - Throws: `SubnetExhaustedError` — N=100〜199 がすべて registry/probe で埋まった場合。
    public static func allocate(
        usedSubnets: Set<String>,
        isAvailable: (String) -> Bool = { _ in true }
    ) throws -> String {
        for n in 100...199 {
            let candidate = "192.168.\(n).0"
            if !usedSubnets.contains(candidate) && isAvailable(candidate) {
                return candidate
            }
        }
        throw SubnetExhaustedError(
            description: "all subnets in 192.168.100.0/24–192.168.199.0/24 are in use or unavailable (100 clusters maximum)"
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
/// クラスタは `nodeCount` 個の連続ポート帯 `[base, base+nodeCount)` を占有する。
/// ClusterRegistry に依存せず、使用済み集合を受け取って純粋に最小空き帯を決定する。
public struct KubeletPortAllocator: Sendable {

    /// 指定ポートが OS レベルで使用可能か確認する。
    ///
    /// POSIX TCP ソケットで `0.0.0.0:port` への bind を試みる。
    /// `SO_REUSEADDR` は付けないため、既に LISTEN しているプロセスがいれば false を返す。
    /// kubelet は `0.0.0.0` で listen するので `INADDR_ANY` で probe する。
    ///
    /// - Parameter port: 確認対象のポート番号。
    /// - Returns: bind 成功(ポート空き)なら `true`、`EADDRINUSE` 等ならば `false`。
    public static func isPortAvailable(_ port: Int) -> Bool {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        defer { close(sock) }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    /// 使用中ポートの集合と OS 占有状況をもとに、次の空きポートを返す。走査範囲は 10250〜10349。
    ///
    /// レジストリ登録済みポートに加え、OS レベルで既に LISTEN しているポート
    /// (旧シングルトン launchd ジョブ等)も避けて割り当てる。
    ///
    /// - Parameters:
    ///   - usedPorts: 登録済みクラスタの kubeletPort 値の集合。
    ///   - isAvailable: ポートが OS 上で使用可能か判定するクロージャ。
    ///     デフォルトは `isPortAvailable(_:)` を使う実装になっており、
    ///     テスト時は差し替えることで OS に依存しない検証が可能。
    /// - Returns: 最小空きポート番号。
    /// - Throws: `PortExhaustedError` — 10250〜10349 がレジストリ使用済みまたは OS 占有で全滅の場合。
    public static func allocate(
        usedPorts: Set<Int>,
        isAvailable: (Int) -> Bool = { isPortAvailable($0) }
    ) throws -> Int {
        for port in 10250...10349 {
            if !usedPorts.contains(port) && isAvailable(port) {
                return port
            }
        }
        throw PortExhaustedError(
            description: "all kubelet ports in 10250–10349 are in use (100 clusters maximum); OS 上で使用中のポートも除外した結果、空きポートが見つかりませんでした"
        )
    }

    /// クラスタが占有する `nodeCount` 個の連続ポート帯 `[base, base+nodeCount)` の base を割り当てる。
    ///
    /// 既存クラスタが占有するポート帯と重ならない最小 base を 10250 から走査して返す。
    /// 各クラスタは base を `ClusterDescriptor.kubeletPort` として永続化し、
    /// ノード i のポートは `base + i`(control-plane=base, worker1=base+1, …) で導出する。
    ///
    /// - Parameters:
    ///   - usedPorts: 登録済みクラスタの kubeletPort (= base) 値の集合。
    ///     帯の幅は `usedNodeCounts[base]` で引く。指定がない base は count=1 とみなす(後方互換)。
    ///   - usedNodeCounts: base → そのクラスタの nodeCount の辞書。省略時は全クラスタ 1 扱い。
    ///   - count: 新たに確保したい連続ポート数(= クラスタの nodeCount)。デフォルト 1。
    ///   - isAvailable: ポートが OS 上で使用可能か判定するクロージャ。テスト時に差し替え可能。
    /// - Returns: 割り当て帯の base ポート番号。
    /// - Throws: `PortExhaustedError` — 10250〜10349 の範囲で `count` 個の連続空き帯が見つからない場合。
    public static func allocateBand(
        usedPorts: Set<Int>,
        usedNodeCounts: [Int: Int] = [:],
        count: Int = 1,
        isAvailable: (Int) -> Bool = { isPortAvailable($0) }
    ) throws -> Int {
        var candidate = 10250
        while candidate + count - 1 <= 10349 {
            // candidate..candidate+count-1 の帯が既存クラスタ帯と重ならないか確認する。
            // 既存クラスタは [base, base+nodeCount) を占有する。
            let bandEnd = candidate + count  // exclusive

            // 既存クラスタの帯と重なるかチェック
            var conflicts = false
            for existingBase in usedPorts {
                let existingCount = usedNodeCounts[existingBase] ?? 1
                let existingEnd = existingBase + existingCount  // exclusive
                // 区間 [candidate, bandEnd) と [existingBase, existingEnd) が重なる条件
                if candidate < existingEnd && bandEnd > existingBase {
                    conflicts = true
                    // 重なる場合は既存帯の末尾まで飛ばす
                    candidate = existingEnd
                    break
                }
            }
            if conflicts { continue }

            // OS probe: 帯内の全ポートが空きか確認
            let allAvailable = (candidate..<bandEnd).allSatisfy { isAvailable($0) }
            if allAvailable {
                return candidate
            }
            candidate += 1
        }
        throw PortExhaustedError(
            description: "cannot find \(count) consecutive free kubelet ports in 10250–10349; 既存クラスタのポート帯と OS 占有を除外した結果、空き帯が見つかりませんでした"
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
