# ADR-0004 — kanata-pod-shim: シムプロセス方式と UDS gRPC IPC

- Status: Accepted
- Date: 2026-06-12
- Deciders: mazrean

## Context

`containerization` の `VZVirtualMachine` はそれを生成したプロセスのアドレス空間に生存する。
kanata (メインデーモン) が crash/restart したとき、管理下の VM を生かし続けるには
VM を別プロセス (shim) に住まわせる必要がある。

S4 スパイク (`docs/spikes/04-shim-liveness.md`) で以下を実証した:

- **T4**: parent が `exit(0)` で終了しても、shim プロセスと VM は生存し続ける
- **T5**: parent が `kill -9` を受けても、shim プロセスと VM は生存し続ける
- 新たな parent プロセスが同一 UDS ソケットに接続し `Status` RPC を呼ぶと、
  `vmState=running` かつ `bootTime` が不変であることを確認 — 同一 VM インスタンスが
  生き続けていることの証拠
- `ping <VM IP>` が parent 死亡前後で一貫して成功 — VmnetNetwork を shim が所有することで
  ネットワーク接続が維持される

macOS では子プロセスは親の終了時に自動 kill されない (孤立プロセスは init が adopt する)。
`setsid()` の成否に関わらず、shim は親の死で終了しない。

## Decision

### 採用: シムプロセス方式

Pod 1 つにつき 1 shim プロセス (`kanata-pod-shim`) を spawn する。
VZVirtualMachine、VmnetNetwork、およびコンテナのライフサイクルはすべて shim が所有する。

### IPC: grpc-swift-2 + UDS gRPC

- grpc-swift-2 (2.4.1) + `GRPCNIOTransportHTTP2` の `.unixDomainSocket(path:)` を使用
- `KanataShimAPI` proto (PodShim サービス): `Status`, `StopVM` を M0/M1 で実装
- `Exec` RPC は M1 送り (`vsock` + vminitd `CreateProcess` との組み合わせで実装)

### spawn 規律

- M1 では `posix_spawn + POSIX_SPAWN_SETSID` を使用 (M0 スパイクでは `Foundation.Process`)
- macOS では `setsid()` が `-1` を返すケース (= 既にプロセスグループリーダー) があるが、
  S4 の実証より shim の生存はこれに依存しないことが確認済み

### ソケットパス・PID ファイル

- ソケット: `/tmp/kanata-shim-<pod-uid>.sock` (M1 で最終確定)
- PID ファイル: `/tmp/kanata-shim-<pod-uid>.pid` (orphan 検出に使用)
- `bootTime`: `LinuxPod.create()` + `startContainer()` 完了直後の Unix タイムスタンプ
  (kanata restart 時の「同一 VM インスタンス」判定に使用)

### orphan ポリシー (T6 で実証)

kanata 起動時に次の順序で orphan を掃除する:

1. PID ファイルを読んでプロセス生存確認 (`kill(pid, 0)`)
2. 死んでいれば socket + pid ファイルを削除
3. 同パスに新 shim を起動

### proto codegen

M0 では `KanataShimAPI` を手書きで実装 (スパイク承認済み)。
M1 以降で `protoc-gen-swift` + `protoc-gen-grpc-swift-2` による codegen に差し替える。

## Consequences

- kanata が crash/restart しても Pod VM は動き続ける — restart 後に同じ UDS に再接続して引き継げる
- VmnetNetwork を shim が所有するため、kanata 側のネットワーク参照は shim 経由になる
- **解決済み (2026-06-13): クロスプロセス VmnetNetwork 共有** — S5 スパイク S5-4 で
  `vmnet_network_configuration_disable_dhcp` + raw `xpc_object_t` 直接渡しにより VM 間 ping 5/5 PASS を実証。
  ADR-0008 にてネットワークオーナープロセス + raw xpc_object_t 配布方式を確定。
  (`docs/adr/0008-network-ownership.md`, `docs/spikes/05-cross-process-vmnet.md`)
- `Exec` RPC は M1 で実装 — M0 では exec を shim 経由で行わない
- shim プロセス数 = Pod 数のため、プロセス起動コストとソケット数がスケールに比例する

## 実証データ

S4 スパイク全テスト結果: `docs/spikes/04-shim-liveness.md`

| テスト | 内容 | 結果 |
|---|---|---|
| T4 | parent clean exit → shim+VM 生存 → 新 parent 再接続 + bootTime 不変 + ping ok | PASS |
| T5 | parent SIGKILL → shim+VM 生存 → 新 parent 再接続 + bootTime 不変 + ping ok | PASS |
| T6 | orphan (dead shim) cleanup + 同ソケットに respawn | PASS |
