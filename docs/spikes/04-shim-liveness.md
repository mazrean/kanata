# 04 — S4 スパイク: シムプロセス VM 生存性検証

- 対象: grpc-swift-2 2.4.1 / GRPCNIOTransportHTTP2 UDS gRPC / Containerization 0.33.4 LinuxPod
- 実装: `Sources/spikes/spike-s4-parent/` + `Sources/spikes/spike-s4-shim/`
- 実行日: 2026-06-12
- 状態: **実行完了 (全テスト PASS, 実 VM 入り)**

## 検証目的

S4 の核心仮説: **kanata (parent プロセス) が死んでも、kanata-pod-shim (child プロセス) と
その管理下の VZVirtualMachine は生き続けられるか** — これが「シムプロセス方式」を採用する根拠。

副次検証として UDS gRPC (PodShim サービス) の疎通・正常終了後の検知・SIGKILL 後の検知も確認。

## 実行方法

```bash
export DEVELOPER_DIR=/Library/Developer/CommandLineTools
make fetch-kernel   # 初回のみ
make spike-s4
```

## 結果 (2026-06-12 v2: 実 VM 入り)

### 総合判定

**GO** — シムプロセス方式の設計前提は全て成立する。

| テスト | 内容 | 結果 | 実 VM 詳細 |
|---|---|---|---|
| T1 | spawn → Status RPC (実 VM bootTime/vmState) | PASS | vmState=running bootTime=1781230572 IP=192.168.71.2 |
| T2 | StopVM → shim 自発終了 → Status fails | PASS | subnet=192.168.72.0/24 |
| T3 | shim SIGKILL → Status fails | PASS | subnet=192.168.72.0/24 |
| **T4** | **parent clean exit → shim+VM 生存 → 新 parent 再接続 + bootTime 不変 + ping ok** | **PASS** | PID=14676 bootTime=1781230585 ping 192.168.75.2=ok |
| **T5** | **parent SIGKILL → shim+VM 生存 → 新 parent 再接続 + bootTime 不変 + ping ok** | **PASS** | PID=14753 bootTime=1781230589 ping 192.168.76.2=ok |
| T6 | orphan (dead shim) cleanup + 同ソケットに respawn | PASS | respawn IP=192.168.74.2 |

### T4/T5 の根拠 (設計仮説の実証)

T4 (parent clean exit):
- `spawn-detached` が実 VM (alpine, sleep infinity) を持つ shim を起動して自分は `exit(0)` で終了
- VM IP: 192.168.75.2 (VmnetNetwork、shim 所有)
- 新 parent (`verify-survival`) が再接続 → `Status` RPC → `vmState=running bootTime=1781230585`
- `ping 192.168.75.2` = ok (VM が Mac から到達可能 = VZVirtualMachine が生きている強い証拠)

T5 (parent SIGKILL):
- `spawn-detached` が boot.txt 書き出し後 10 秒 linger 中に `kill -9` される
- 親の死後も shim PID=14753 は `kill -0` で生存確認済み
- 新 parent が再接続 → `vmState=running bootTime=1781230589` (不変)
- `ping 192.168.76.2` = ok

**VZVirtualMachine は parent プロセスの生死に依存しない。**
kanata が crash/restart しても VM は動き続け、新 kanata が同じ UDS ソケットに接続して
その VM を引き継ぐことができる。

### VM ブート完了時刻 (bootTime)

`bootTime` は `LinuxPod.create()` + `startContainer("app")` 完了直後の Unix タイムスタンプ。
T4/T5 で parent 死亡前後の bootTime が一致することで「同一 VM インスタンスが生き続けている」ことを実証。

(旧版メモ: 以前の v1 では bootTime が shim 起動時刻のみで実 VM の証拠がなかった。v2 で解消済み。)

### setsid() の動作

macOS の `Foundation.Process` 経由で spawn されたとき、shim 内の `setsid()` が `-1` を返す
ケースがある (= 呼び出し時点でプロセスグループリーダーになっている)。ただし T4/T5 の実証より、
`setsid()` の成否に関わらずシムは親の死で終了しないことが確認できた。

macOS では子プロセスは親の終了時に自動 kill されない (孤立プロセスは init が adopt する)。

## 判明事項

### UDS gRPC の動作

- `GRPCNIOTransportHTTP2Posix` の `.unixDomainSocket(path:)` で UDS 上の HTTP/2 gRPC が動作する
- プロセスが終了するとソケットが消え、次の RPC で即座に `Connection refused (errno: 61)` が返る
- 複数の parent インスタンスから同じ UDS ソケットに順次接続できる (T4/T5 で実証)

### VmnetNetwork の所有権

T4/T5 では VmnetNetwork を shim プロセスが所有し、parent 終了後も network 参照が shim 内に
維持されていることで VM の L2 接続が切れない。ping 応答はこれを直接的に証明している。

### parent 起動時の orphan 掃除 (T6)

1. PID ファイルを読んでプロセス生存確認 (`kill(pid, 0)`)
2. 死んでいれば socket + pid ファイルを削除
3. 同パスに新 shim を起動

これをスタートアップルーティンとして組み込めば、前回の kanata が異常終了していても
安全に引き継げる。

### Exec RPC について

`shim.proto` の `Exec` RPC は今回未実装。T4/T5 で「同一 VM インスタンスへの再接続」が
`bootTime` + ping の一致で成立したため、Exec の実装は M1 送りとする。M1 では `vsock` 経由の
vminitd `CreateProcess` RPC と組み合わせて実装する。

### 手書き SwiftProtobuf と grpc-swift-2 スタブ

- `KanataShimAPI` に手書き実装 (S4 スパイクとして承認済み)
- M1 以降で `protoc-gen-swift` + `protoc-gen-grpc-swift-2` による codegen に差し替える
- ADR-0008 草案に明記

## ADR-0004: kanata-pod-shim IPC 実装 → 昇格済み

この草案は `docs/adr/0004-shim-process-per-pod.md` に昇格した。詳細はそちらを参照。

主要決定:
- grpc-swift-2 (2.4.1) + GRPCNIOTransportHTTP2 UDS gRPC 採用
- spawn 規律: posix_spawn + POSIX_SPAWN_SETSID (M1 で差し替え)
- VmnetNetwork は shim が所有 (parent に依存しない)
- Exec RPC は M1 送り

## 未解決事項

### クロスプロセス VmnetNetwork 共有 (survey §4 レジスタ #3)

**状態: 未検証 — M1 送り**

ストレッチ課題として「別プロセスの shim 2 つが同一 VmnetNetwork インスタンスに参加できるか」を
検証する予定だったが、M0 の時間内に実施できなかった。

- **何が未明か**: `VmnetNetwork` は現在 shim プロセス内でインスタンスを生成・所有している。
  別プロセスの shim が同一 L2 ネットワークに参加するには、`VmnetNetwork` の参照を
  プロセス跨ぎで共有 (または再アタッチ) できる必要がある。これが可能かどうか不明。

- **M1 への影響**: Pod 間通信 (同一ノードの VM どうし) の実現方式を左右する。
  もし不可能なら、ネットワーク所有を別デーモン (network-manager shim 等) に分離する
  アーキテクチャが必要になる可能性がある。

- **参照**: survey §4 レジスタ #3 — `VmnetNetwork` の VMXNET3 実装が非公開 API を
  経由しているかどうか、またプロセス外共有の可否の調査が必要。

## 出典

- [grpc-swift-2 2.4.1](https://github.com/grpc/grpc-swift-2)
- [grpc-swift-nio-transport 2.8.0](https://github.com/grpc/grpc-swift-nio-transport)
- [grpc-swift-protobuf 2.4.0](https://github.com/grpc/grpc-swift-protobuf)
- 結果ログ: `.artifacts/logs/s4-results.log`
