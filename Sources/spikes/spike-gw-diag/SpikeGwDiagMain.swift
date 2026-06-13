// spike-gw-diag — ゲートウェイ shim の gw コンテナに Exec RPC を送る診断ツール
//
// 用途: numgen/conntrack の切り分け診断。
//
// 使い方:
//   swift build --product spike-gw-diag
//   codesign --force --sign - --entitlements signing/vm.entitlements \
//     .build/arm64-apple-macosx/debug/spike-gw-diag
//
//   # テスト1: numgen inc が increment するか
//   ./spike-gw-diag test1
//
//   # テスト2: conntrack フロー確認 (ClusterIP を引数で渡す)
//   ./spike-gw-diag test2 10.96.0.100
//
//   # 任意コマンド (sh -c 経由)
//   ./spike-gw-diag exec "nft list ruleset"
//
// GW shim socket: ~/.kanata/run/kanata-gateway.sock (デフォルト)
// socket パスを変えたい場合は --socket で指定。

import ArgumentParser
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import KanataShimAPI

@main
@available(macOS 26.0, *)
struct SpikeGwDiag: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "spike-gw-diag",
        abstract: "Gateway shim gw コンテナ Exec 診断ツール",
        subcommands: [Test1.self, Test2.self, Exec.self]
    )
}

// MARK: - 共通 Exec ヘルパ

@available(macOS 26.0, *)
func execInGW(socketPath: String, script: String) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
    let args = ["sh", "-c", script]
    return try await withGRPCClient(
        transport: .http2NIOPosix(
            target: .unixDomainSocket(path: socketPath),
            transportSecurity: .plaintext
        )
    ) { grpcClient in
        let client = PodShim.Client(wrapping: grpcClient)

        let setupMsg: ShimV1_ExecClientMessage = {
            var setup = ShimV1_ExecSetup()
            setup.containerID = "gw"
            setup.processID = UUID().uuidString
            setup.command = args
            setup.env = ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"]
            setup.tty = false
            var msg = ShimV1_ExecClientMessage()
            msg.setup = setup
            return msg
        }()
        let closeMsg: ShimV1_ExecClientMessage = {
            var msg = ShimV1_ExecClientMessage()
            msg.stdinClose = true
            return msg
        }()

        let req = GRPCCore.StreamingClientRequest(of: ShimV1_ExecClientMessage.self) { writer in
            try await writer.write(setupMsg)
            try await writer.write(closeMsg)
        }

        return try await client.exec(request: req) { response in
            var stdoutData = Data()
            var stderrData = Data()
            var exitCode: Int32 = -1
            for try await msg in response.messages {
                switch msg.payload {
                case .stdoutChunk(let d): stdoutData.append(d)
                case .stderrChunk(let d): stderrData.append(d)
                case .exitCode(let c): exitCode = c
                case .none: break
                }
            }
            return (
                exitCode,
                String(data: stdoutData, encoding: .utf8) ?? "",
                String(data: stderrData, encoding: .utf8) ?? ""
            )
        }
    }
}

// MARK: - Test1: numgen inc が increment するか

@available(macOS 26.0, *)
struct Test1: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "test1",
        abstract: "numgen inc が per-evaluation で increment するかテスト"
    )

    @Option(name: .long, help: "GW shim socket path")
    var socket: String = "\(NSHomeDirectory())/.kanata/run/kanata-gateway.sock"

    mutating func run() async throws {
        print("==> Test1: numgen inc カウンタテスト")
        print("    nft table ip ngt を作成 → ping 10回 → c0/c1 を確認\n")

        // nft テーブル作成 + chain。
        // vmap の値は verdict 専用のため counter は直接置けない。
        // rule1 で numgen 値を meta mark にセットし、rule2/rule3 で mark 別に counter 計測する。
        let setup = """
        nft -f - <<'NFTEOF'
        table ip ngt {
          chain out {
            type filter hook output priority 0; policy accept;
            ip daddr 127.0.0.2 meta mark set numgen inc mod 2
            ip daddr 127.0.0.2 meta mark 0 counter
            ip daddr 127.0.0.2 meta mark 1 counter
          }
        }
        NFTEOF
        """
        let r1 = try await execInGW(socketPath: socket, script: setup)
        if r1.exitCode != 0 {
            print("ERROR: nft setup failed (exit=\(r1.exitCode))")
            print("stderr:", r1.stderr)
            return
        }
        print("[1] nft table created")

        // ping 10回 (127.0.0.2 は lo にある場合のみ応答するが numgen は評価される)
        // 127.0.0.2 が応答しなくても ICMP packet がカーネルに届き chain を通る
        let ping = "for i in $(seq 1 10); do ping -c1 -W1 127.0.0.2 >/dev/null 2>&1 || true; done"
        let r2 = try await execInGW(socketPath: socket, script: ping)
        print("[2] ping ×10 done (exit=\(r2.exitCode))")

        // chain 全体を表示 (rule2=mark0=c0、rule3=mark1=c1 の packets 値を読む)
        let readChain = try await execInGW(socketPath: socket, script: "nft list chain ip ngt out")
        print("\n--- nft list chain ip ngt out ---")
        print(readChain.stdout.trimmingCharacters(in: .whitespacesAndNewlines))

        // クリーンアップ
        _ = try? await execInGW(socketPath: socket, script: "nft delete table ip ngt")
        print("\n[3] table deleted")

        print("""

        === 判定 ===
        mark0≈5, mark1≈5 → numgen inc は動作 → LB の偏りは conntrack 側 → test2 へ
        mark0=10, mark1=0 → numgen inc がカーネルで stuck → これが根因
        """)
    }
}

// MARK: - Test2: conntrack フロー確認

@available(macOS 26.0, *)
struct Test2: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "test2",
        abstract: "conntrack フロー数と DNAT 先を確認 (LB curl 後に実行)"
    )

    @Argument(help: "ClusterIP アドレス (例: 10.96.0.100)")
    var clusterIP: String

    @Option(name: .long, help: "GW shim socket path")
    var socket: String = "\(NSHomeDirectory())/.kanata/run/kanata-gateway.sock"

    mutating func run() async throws {
        print("==> Test2: conntrack フロー確認 (ClusterIP=\(clusterIP))")

        // /proc/net/nf_conntrack で確認 (conntrack コマンドが無い alpine でも使える)
        let script = "cat /proc/net/nf_conntrack 2>/dev/null | grep '\(clusterIP)' || echo '(no entries)'"
        let result = try await execInGW(socketPath: socket, script: script)
        print("\n--- /proc/net/nf_conntrack | grep \(clusterIP) ---")
        print(result.stdout.isEmpty ? "(empty)" : result.stdout)

        // nf_conntrack_count
        let count = try await execInGW(socketPath: socket, script: "cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null")
        print("\nnf_conntrack_count:", count.stdout.trimmingCharacters(in: .whitespacesAndNewlines))

        print("""

        === 判定 ===
        エントリが 1 本 (同じ backend DNAT 先) → conntrack reuse: 同一 5-tuple でルールが評価されていない
        エントリが 20 本で全部 backend-a   → numgen が毎回 0 を返している
        エントリが 20 本で分散             → LB は動いているが別の問題
        """)
    }
}

// MARK: - Exec: 任意コマンド

@available(macOS 26.0, *)
struct Exec: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "exec",
        abstract: "gw コンテナで任意のシェルスクリプトを実行"
    )

    @Argument(help: "sh -c に渡すスクリプト")
    var script: String

    @Option(name: .long, help: "GW shim socket path")
    var socket: String = "\(NSHomeDirectory())/.kanata/run/kanata-gateway.sock"

    mutating func run() async throws {
        let result = try await execInGW(socketPath: socket, script: script)
        if !result.stdout.isEmpty { print(result.stdout, terminator: "") }
        if !result.stderr.isEmpty { fputs(result.stderr, stderr) }
        if result.exitCode != 0 {
            fputs("exit code: \(result.exitCode)\n", stderr)
            throw ExitCode(result.exitCode)
        }
    }
}
