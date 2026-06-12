# ADR-0006 — LinuxPod を Pod 基盤として採用 + コンテナ再起動戦略

- Status: Accepted
- Date: 2026-06-12
- Deciders: mazrean

## Context

kanata は各 Kubernetes Pod を macOS 上の Linux VM として実行する。
VM ランタイムとして `containerization` 0.33.4 の `LinuxPod` を採用するかを S1 スパイク
(`docs/spikes/01-linuxpod.md`) で検証した。

### S1 検証結果 (GO 条件付き)

| 検証項目 | 結果 |
|---|---|
| net ns 共有 (`shareProcessNamespace=true`) | PASS |
| PID ns 共有 | PASS |
| cgroup v2 制限反映 | PASS |
| **コンテナ単独再起動** (`stopContainer → startContainer`) | **FAIL** |
| Phase 2: vmnet curl (entitlement のみ、root 不要) | PASS |

`stopContainer` 後のコンテナ状態は `created` に遷移しない —
**LinuxPod には `restartPolicy` をコンテナ単位で実現する API がない**。

VM ブート時間: 333 ms (M3 Mac、目標 1 s 以内を達成)。

### コンテナ再起動の 2 案

**代替 A: Pod VM ごと再起動**
- コンテナが 1 つ dead になったら Pod 全体 (VM) を再起動
- 実装コストが低い。デメリット: 同一 Pod の他コンテナも巻き添え
- K8s 仕様逸脱: 単独コンテナ再起動が本来の仕様だが、単一コンテナ Pod では差が出ない

**代替 B: vminitd gRPC `CreateProcess` 直叩き**
- `vsock port 1024` の `SandboxContext.CreateProcess` RPC を呼ぶ
- `LinuxPod` を迂回した独自コンテナ状態機械が必要
- コンテナ単位の `restartPolicy` を実現できるが実装コストが高い
- 補足: rootfs ブロックデバイスは `stopContainer` 後もゲスト側に
  `/run/container/<id>/rootfs` としてマウント済みのまま残るため、
  新しい container id + 既存 rootfs パスを OCI Spec に指定することで
  完全な LinuxPod 迂回が不要になる可能性がある

## Decision

### LinuxPod を Pod 基盤として採用

`containerization` 0.33.4 の `LinuxPod` を kanata の Pod 基盤として採用する。
net ns 共有・cgroup v2・vmnet (entitlement のみ) がすべて成立している。

### コンテナ再起動戦略: M0-M5 は代替 A (VM 再起動)

M0-M5 では **代替 A (Pod VM ごと再起動)** を採用する。

- `restartPolicy: Never` 以外はコンテナ dead 時に Pod 全体 (VM) を再起動
- **K8s セマンティクス逸脱の明示**: 本来は単独コンテナ再起動が仕様。VM 再起動では
  同一 Pod の他コンテナも巻き添えになり `restartCount` が加算される
- 単一コンテナ Pod では M5 まで差が出ないため許容する

### M6 での最終判断

M6 (restartPolicy/probes 実装フェーズ) で以下を行う:

1. 代替 B のプローブを 30 分実施 (`vsock` + `CreateProcess` + 既存 rootfs パス)
2. 結果に応じて A のまま継続するか B に移行するかを決定

## Consequences

- M0-M5 では複数コンテナ Pod のコンテナ単独再起動は非対応
- VM 再起動コスト (~370 ms) が `restartPolicy: Always` の重さになる
- M6 で代替 B を選んだ場合、`KanataShimAPI` に `RestartContainer` RPC を追加し
  `vsock + vminitd` の実装が必要になる
- `containerization` の API 変更に対して `LinuxPod` の主要 API を追跡する必要がある
  (現在 `.exact("0.33.4")` でピン止め)

## 実証データ

S1 スパイク全テスト結果: `docs/spikes/01-linuxpod.md`
