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

### コンテナ再起動戦略: 代替 A (VM 再起動) を最終決定

**代替 A (Pod VM ごと再起動)** を kanata の恒久的な再起動戦略として採用する。

M6 (2026-06-13) で代替 B の実現可能性を `LinuxPod.swift` ソースで検証した結果、**代替 B は不可と確定した**:

- `LinuxPod.execInContainer` は `container.state == .started` を guard する
  (`.build/index-build/checkouts/containerization/Sources/Containerization/LinuxPod.swift:1051`)
- `LinuxPod.startContainer` は `container.state == .created` のみ受け付ける (line 724)
- コンテナ状態機械は `.registered → .created → .started → .stopped` で逆遷移 API がない
- 停止済みコンテナに対して CreateProcess を投げる方法がなく、
  既存 rootfs を再利用した軽量再起動は LinuxPod API 上実現不可能

#### 代替 A の利点

- **K8s の「コンテナ再起動で rootfs リセット」セマンティクスに合致する**。
  VM を再起動するとイメージが再 unpack されコンテナ内の書き込み層がリセットされる。
  代替 B (既存 rootfs 再利用) では逆に書き込み層が残るため、むしろ K8s 仕様に反する。
- 実装コストが低く、`CrashLoopBackOff` / `restartCount` / `lastState` を正確に実装できる

#### 代替 A の欠点・制約

- **multi-container Pod では 1 コンテナの再起動が他コンテナを巻き添えにする**。
  `restartCount` はコンテナ単位ではなく Pod 全体のリスタート回数になる。
  単一コンテナ Pod (kanata の主要ユースケース) では K8s 仕様との差は出ない。
- VM 再起動コスト (~370 ms) が `restartPolicy: Always` の最小再起動間隔になる

## Consequences

- 複数コンテナ Pod のコンテナ単独再起動は非対応(VM 全体再起動のみ)
- VM 再起動コスト (~370 ms) が `restartPolicy: Always` の最小再起動間隔になる
- VM 再起動により rootfs がリセットされ、K8s の「コンテナ再起動で書き込み層リセット」
  セマンティクスを自然に満たす
- `containerization` の API 変更に対して `LinuxPod` の主要 API を追跡する必要がある
  (現在 `.exact("0.33.4")` でピン止め)

## 実証データ

S1 スパイク全テスト結果: `docs/spikes/01-linuxpod.md`
