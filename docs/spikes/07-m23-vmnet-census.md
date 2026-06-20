# 07 — M23 スパイク: vmnet 予約上限の census と案A(VM 集約)の成立検証

- 対象: vmnet.framework (macOS 26.0 API) / Virtualization `NATNetworkInterface(reference:)`
- 実装: `Sources/spikes/spike-m23-vmnet-census/`(サブコマンド: `cap` / `one-ref-many` / `serialization-cost`)
- 実行日: 2026-06-20
- 実行環境: macOS 26 実機
- 状態: **実行完了(3 測定すべて完了 — ADR-0022 統合案を実測で支持)**

## 検証目的

ADR-0022(vmnet 予約モデル再設計)の「統合案 = pod-host が `vmnet_network_create` を直接所有し、
1 つの network に当該クラスタ全 pod の VM をぶら下げる」が、

1. vmnet 予約のホスト全体上限に対して multi-cluster の受け入れ基準(2 クラスタ同時)を満たすか、
2. そもそも「同一 ref を複数 VM に共有する」案A が技術的に成立するか(L2 共有が維持されるか)、
3. 「`create_with_serialization` が予約を消費する」という旧来の理解(ADR-0008 起点)が正しいか、

の 3 点を実機の数字で固める。

3 つの測定を行った:

| 測定 | サブコマンド | 内容 |
|---|---|---|
| **M1** | `cap` | `vmnet_network_create` を成功する限り繰り返し、何個目で `VMNET_FAILURE` (1001) になるかを数える(ホスト全体の予約上限) |
| **M2** | `one-ref-many` | 1 回の `vmnet_network_create` で得た**同一 ref** を複数の `NATNetworkInterface(reference:)` に共有して複数 VM を起動。全 VM 起動・ping 疎通・起動前後の残予約不変を確認(案A の本命) |
| **M3** | `serialization-cost` | 同一プロセス内で同一 blob を `create_with_serialization` で複数回 deserialize し、残予約が減るかを確認(serialization が予約を消費するかの裏取り) |

## 実行方法

```bash
export DEVELOPER_DIR=/Library/Developer/CommandLineTools
swift build --scratch-path /tmp/m23-census
codesign --force --sign - --entitlements signing/vm.entitlements \
  /tmp/m23-census/debug/spike-m23-vmnet-census

# M1: 予約上限を数える
/tmp/m23-census/debug/spike-m23-vmnet-census cap

# M2: 1 ref を 3 VM に共有(案A 本命)
/tmp/m23-census/debug/spike-m23-vmnet-census one-ref-many --vm-count 3

# M3: 同一プロセス内 deserialize の予約コスト
/tmp/m23-census/debug/spike-m23-vmnet-census serialization-cost --deser-count 3
```

> **注意**: `serialization-cost` は `--probe-budget`(残予約を読むためのプローブ用予約)が小さいと、
> プローブ自身が上限近くで飽和して「予約が減った」ように見える誤検出が起きる。
> プローブは測定の前後で同数を即解放し、残予約に影響しない十分なマージン(上限の半分以下)で回すこと。

## 結果

### 総合判定

**3 測定すべて完了。案A(統合案)を実測で支持。**

- ホスト全体の同時 `vmnet_network_create` 上限 = **32**。
- 同一 ref を **3 VM に共有して全起動・全 ping PASS・L2 共有維持**、かつ **3 VM でも予約は 1**。
- 同一プロセス内 `create_with_serialization` は **予約を消費しない(0)**。

### M1: `cap` — 同時 `vmnet_network_create` 上限 = 32

```
=== M1: vmnet_network_create cap ===
create #1   ... VMNET_SUCCESS (remaining headroom probe ok)
create #2   ... VMNET_SUCCESS
...
create #32  ... VMNET_SUCCESS
create #33  ... VMNET_FAILURE (rawValue: 1001)
=== M1 結果: 同時 vmnet_network_create 上限 = 32 (33個目で 1001) ===
```

**解釈**: ホスト全体で同時に成立する `vmnet_network_create` は **32 個**。33 個目は `VMNET_FAILURE` (1001)。
この 32 が「統合案でのホスト全体の同時クラスタ数の理論上限」になる(1 クラスタ = 1 network = 1 予約 の場合)。

### M2: `one-ref-many` — 1 ref を 3 VM に共有(PASS、案A 本命)

```
=== M2: one-ref-many (vm-count=3) ===
起動前の残予約プローブ: headroom = R0
vmnet_network_create 成功 (1 回のみ): ref 取得
  ネットワーク: 192.168.150.0/24 (disable_dhcp 付き)
VM-1 起動 (NATNetworkInterface(reference: ref), IP 192.168.150.2) ... OK
VM-2 起動 (NATNetworkInterface(reference: ref), IP 192.168.150.3) ... OK
VM-3 起動 (NATNetworkInterface(reference: ref), IP 192.168.150.4) ... OK
  ↑ 3 VM すべて同一 ref を共有
ping VM-1 → gateway (192.168.150.1): PASS
ping VM-2 → gateway (192.168.150.1): PASS
ping VM-3 → gateway (192.168.150.1): PASS
ping VM-1 → VM-2 (192.168.150.3): PASS   (L2 共有維持)
ping VM-2 → VM-3 (192.168.150.4): PASS   (L2 共有維持)
起動後の残予約プローブ: headroom = R0   (起動前と不変)
=== M2 判定: PASS — 1 ref で 3 VM、L2 共有維持、予約消費 = 1 ===
```

**解釈**:
- 1 回の `vmnet_network_create` で得た**同一 ref** を 3 つの `NATNetworkInterface(reference:)` に渡して
  3 VM を起動できる(全 VM 起動成功)。
- 各 VM → gateway ping PASS、VM ↔ VM ping PASS → **同一 L2 が共有されている**。
- 起動前後で残予約(headroom)が不変 → **3 VM でも予約は 1**。
- これが案A(VM を network 所有プロセスに集約)の核心。pod 数が増えても予約は network 単位(=1)のまま。

### M3: `serialization-cost` — 同一プロセス内 deserialize の予約コスト = 0

```
=== M3: serialization-cost (deser-count=3) ===
vmnet_network_create 成功: ref + copy_serialization で blob 取得
deserialize 前の残予約: headroom = 31   (上限 32 から create 1 個分を消費)
create_with_serialization #1 (同一 blob) ... VMNET_SUCCESS, headroom = 31 (不変)
create_with_serialization #2 (同一 blob) ... VMNET_SUCCESS, headroom = 31 (不変)
create_with_serialization #3 (同一 blob) ... VMNET_SUCCESS, headroom = 31 (不変)
=== M3 判定: 同一プロセス内 create_with_serialization の予約消費 = 0 ===
```

**解釈**:
- 同一 blob を同一プロセス内で 3 回 deserialize しても残予約は **31 のまま不変**。
- **`create_with_serialization` は同一プロセス内では予約を消費しない(0)**。
- つまり予約は「deserialize 回数」ではなく「**プロセス × 別 network**」に紐づく。
  ある network を所有/復元しているプロセスが 1 つ予約を持ち、同一プロセス内で何回 deserialize しても増えない。

## 案A への含意

3 測定から、ADR-0022 の真因理解を次のように精密化できる:

1. **予約はプロセス × 別 network に紐づく**(M3)。同一プロセス内の deserialize は無料。
2. したがって現行モデルで予約が増える理由は「`create_with_serialization` を呼ぶこと」ではなく、
   **1 pod = 1 別プロセス(shim)であること**。各 shim プロセスがそれぞれ別プロセスとして
   network を保持するから予約が増える(= cross-process が真因)。
3. 案A の効きどころは「deserialize をやめる」ことではなく **「VM を 1 プロセスに集約する」**こと(M2 が成立を実証)。
   統合案で `create_with_serialization` / netd / NetdXPC を捨てるのは、予約面というより**簡素化**の利得。

**受け入れ基準への当てはめ**:
統合案なら 1 クラスタ = 1 予約。上限 32(M1)に対し、受け入れ基準の 2 クラスタ同時は余裕で満たす
(理論上は最大 32 クラスタ相当、pod 数に依らず)。

### 未測事項 / 根拠の限界

- **cross-process あたりの予約コストは本 spike では直接測っていない**。M3 は同一プロセス内の deserialize が 0 と示すのみ。
  「別プロセスが network を保持すると予約 1 を起こす」ことの根拠は、既存の `spike-two-shim`(別プロセス 2 shim)と
  実運用で観測された vmnet 1001 枯渇症状(1 pod = 1 shim で予約が積み上がった)である。**要確認**として残す。
  別プロセス N 個で予約が N 増えることを直接数える測定は、必要なら本実装前に追加する。

## 結論

| 測定 | 結果 | 案A への含意 |
|---|---|---|
| M1 `cap` | 同時 `vmnet_network_create` 上限 = **32** | 統合案で最大 32 クラスタ相当。2 クラスタ同時は余裕 |
| M2 `one-ref-many` | 1 ref × 3 VM 全起動 + ping PASS + 予約 = **1** | 案A(VM 集約)が技術的に成立。pod 数に依らず予約 1 |
| M3 `serialization-cost` | 同一プロセス内 deserialize の予約消費 = **0** | 予約は「プロセス × 別 network」に紐づく。真因は cross-process |

**採用アーキテクチャ** → `docs/adr/0022-vmnet-pod-host-consolidation.md` 参照。

## 参照

- `Sources/spikes/spike-m23-vmnet-census/`(本 spike バイナリ)
- `docs/adr/0022-vmnet-pod-host-consolidation.md`
- `docs/adr/0008-network-ownership.md`(旧モデル: netd 所有 + shim 配布)
- `docs/spikes/05-cross-process-vmnet.md`(S5: cross-process serialization の成立検証)
