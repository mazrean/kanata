# 05 — S5 スパイク: クロスプロセス VmnetNetwork 共有

- 対象: containerization 0.33.4 / VmnetNetwork + vmnet.framework (macOS 26.0 API)
- 実装: `Sources/spikes/spike-s5-proc-a/`, `Sources/spikes/spike-s5-proc-b/`, `Sources/spikes/spike-s5-proc-net/`
- 実行日: 2026-06-12 (S5-1/S5-2/S5-3), 2026-06-13 (S5-4)
- 状態: **実行完了 (S5-4 PASS — ADR-0008 確定)**

## 検証目的 (未解決事項: docs/spikes/04-shim-liveness.md §未解決事項)

shim プロセスが Pod ごとに独立している設計 (ADR-0004) において、複数の shim が同一の
`VmnetNetwork` に参加できるかどうかを確認する。

4つのアプローチを検証した:

| 案 | 内容 |
|---|---|
| **S5-1** | 2 プロセスがそれぞれ独立して `VmnetNetwork.init()` を呼ぶ。同一サブネット指定すれば同一 L2 に乗るか確認 |
| **S5-2** | `vmnet_network_copy_serialization` API を containerization 経由で呼び、xpc_object を proc-b に渡す |
| **S5-3** | vmnet C API 直接呼び出しで network 作成 → serialization → blob をファイルに書き出し → proc-b が xpc_dictionary 再構築して `vmnet_network_create_with_serialization` → `NATNetworkInterface(reference:)` で VM ブート → ping |
| **S5-4** | apple/container (ReservedVmnetNetwork) の忠実再現: disable_dhcp + raw `xpc_object_t` をそのまま渡す (分解・再構築なし) → 2 つの VM に NATNetworkInterface → ping |

## 実行方法

```bash
export DEVELOPER_DIR=/Library/Developer/CommandLineTools
make spike-s5
```

## 結果

### 総合判定

**S5-4 PASS** — `vmnet_network_configuration_disable_dhcp` + raw `xpc_object_t` をそのまま `vmnet_network_create_with_serialization` に渡すことで同一 L2 の確立を実証した。

### S5-1: 独立 VmnetNetwork + 同一サブネット指定 (FAIL)

proc-a ログ (成功):
```
VmnetNetwork 作成 (fixedSubnet=true)
  subnet: 192.168.108.0/24
  setting up interface eth0 with v4 192.168.108.2/24
VM-A 起動完了: IP=192.168.108.2
```

proc-b ログ (失敗):
```
VmnetNetwork 作成 (fixedSubnet=true)
Error: failed to create vmnet network with status vmnet_return_t(rawValue: 1001)
```

`rawValue: 1001` = `VMNET_FAILURE`。

**解釈**: `vmnet_network_create` のドキュメントには "attempts to reserve the configuration" と明記。同一サブネットは proc-a が reserve 済みのため proc-b は作成不可。

### S5-2: 静的解析 (不可)

macOS 26.0 SDK に以下の API が存在することを確認:

```c
// vmnet.h (API_AVAILABLE(macos(26.0)))
xpc_object_t vmnet_network_copy_serialization(vmnet_network_ref network, vmnet_return_t *status);
vmnet_network_ref vmnet_network_create_with_serialization(xpc_object_t network, vmnet_return_t *status);
```

containerization 0.33.4 の `VmnetNetwork.reference` は `private`:

```swift
nonisolated(unsafe) private let reference: vmnet_network_ref  // private
```

containerization の VmnetNetwork ラッパー経由では API を呼べない。しかし、`NATNetworkInterface` の `reference` は `public` であり、S5-3/S5-4 で C API を直接使う方針に切り替えた。

### S5-3: vmnet C API 直接 + serialization blob ファイル渡し (FAIL)

**proc-a ログ:**
```
vmnet C API: vmnet_network_configuration_create (VMNET_SHARED_MODE)
  サブネット設定完了: 192.168.109.0/24
  vmnet_network_create 成功
vmnet_network_copy_serialization 試行
  serialization 成功
  xpc_object type=XPC_TYPE_DICTIONARY, networkSerialization=120 bytes
  blob 書き出し完了: /tmp/s5-netblob.bin (120 bytes)
NATNetworkInterface で VM-A を起動
  VM-A 実際の IP: 192.168.109.2
```

**proc-b ログ:**
```
blob 読み込み完了: 120 bytes
xpc_dictionary_create_empty → xpc_dictionary_set_data("networkSerialization", ...) → vmnet_network_create_with_serialization
  vmnet_network_create_with_serialization 成功
NATNetworkInterface で VM-B を起動
  VM-B 実際の IP: 192.168.109.3
ping VM-B → VM-A: 5 packets transmitted, 0 received, 100% packet loss → FAIL
```

**S5-3 FAIL の原因 (S5-4 で特定):**
- `vmnet_network_copy_serialization` が返す `xpc_object_t` を `xpc_dictionary_get_data` でバイト列に分解し、`xpc_dictionary_create_empty` + `xpc_dictionary_set_data` で再構築した辞書を渡していた
- この再構築した辞書は正しく `VMNET_SUCCESS` を返したが、元の `xpc_object_t` が持つメタデータを失い、別 L2 として扱われた
- さらに `vmnet_network_configuration_disable_dhcp` を呼んでいなかった

### S5-4: apple/container 忠実再現 + raw xpc_object_t (PASS)

**実装変更点 (apple/container との差分埋め):**
1. `vmnet_network_configuration_disable_dhcp(config)` を呼ぶ
2. `vmnet_network_copy_serialization` の戻り値 (`xpc_object_t`) を **そのまま** `vmnet_network_create_with_serialization` に渡す (バイト列への分解・再構築をしない)
3. ネットワークオーナープロセス (proc-net) が VM を一切起動しない

**proc-net ログ:**
```
=== S5-4 Proc-Net 開始 ===
vmnet_network_configuration_create (VMNET_SHARED_MODE)
  vmnet_network_configuration_disable_dhcp 呼び出し完了
  サブネット設定: 192.168.109.0/255.255.255.0
  vmnet_network_create 成功
  vmnet_network_copy_serialization 成功: raw xpc_object_t 取得
--- フェーズ 1: raw xpc_object_t を 2 回 deserialize ---
  refA 取得成功
  refB 取得成功
VM-A 起動中 (refA + NATNetworkInterface)
  VM-A 実際の IP: 192.168.109.2
VM-B 起動中 (refB + NATNetworkInterface)
  VM-B 実際の IP: 192.168.109.3
VM-B → VM-A ping 試行: 192.168.109.2
```

**最終結果:**
```
=== S5-4 結果 (inproc: raw xpc_object_t × 2 deserialize) ===
ネットワーク: 192.168.109.0/24 (disable_dhcp 付き、C API 直接作成)
VM-A IP: 192.168.109.2 (refA + NATNetworkInterface)
VM-B IP: 192.168.109.3 (refB + NATNetworkInterface、同一 xpc_object_t から)
ping VM-B → VM-A: PASS (exit=0)
ping stdout:
PING 192.168.109.2 (192.168.109.2): 56 data bytes
64 bytes from 192.168.109.2: seq=0 ttl=64 time=0.471 ms
64 bytes from 192.168.109.2: seq=1 ttl=64 time=0.491 ms
64 bytes from 192.168.109.2: seq=2 ttl=64 time=0.686 ms
64 bytes from 192.168.109.2: seq=3 ttl=64 time=0.397 ms
64 bytes from 192.168.109.2: seq=4 ttl=64 time=0.489 ms
--- 192.168.109.2 ping statistics ---
5 packets transmitted, 5 packets received, 0% packet loss
S5-4 inproc 判定: PASS — raw xpc_object_t 再利用で同一 L2 確認
```

**S5-4 が確認した事実 (同一プロセス内):**
- `vmnet_network_configuration_disable_dhcp` + raw `xpc_object_t` 渡しで同一 L2 確立 **(同一プロセス内)**
- `vmnet_network_create_with_serialization` を同一 raw `xpc_object_t` に対して複数回呼んでもすべて同一 L2 に参加する (同一プロセス内で実証)
- S5-3 の失敗原因は xpc_object_t の分解・再構築にある (辞書のメタデータが失われる)
- apple/container の `NonisolatedInterfaceStrategy` が `additionalData.underlying` をそのまま渡すのが正しい実装

**S5-4 の証拠範囲と未実証事項:**
S5-4 は同一プロセス内での検証。実行したのは「1 プロセスが所有する raw xpc_object_t を同一プロセス内で 2 回 deserialize する」実験であり、**XPC プロセス境界を越えた raw xpc_object_t の転送は実行していない**。本番構成 (kanata-netd → pod-shim 間の実 XPC 接続) での動作根拠は apple/container の上流本番実績のみ。実 XPC 越しの検証は M2 の kanata-netd 統合テストで行う (M2 ゲート)。

## 結論

| 案 | 判定 | 理由 |
|---|---|---|
| S5-1 (独立 VmnetNetwork、同一サブネット) | **FAIL** | `vmnet_network_create` が VMNET_FAILURE — subnet reserve 競合 |
| S5-2 (containerization 経由 serialization) | **不可** | `VmnetNetwork.reference` が `private` |
| S5-3 (C API 直接 + serialization blob ファイル渡し) | **FAIL** | xpc_object_t の分解・再構築で L2 共有失敗 |
| S5-4 (apple/container 忠実再現: disable_dhcp + raw xpc_object_t) | **PASS (inproc)** | 同一プロセス内で VM-B → VM-A ping 5/5 PASS (rtt ~0.5ms)。XPC 越しは未実証 |

**採用アーキテクチャ** → `docs/adr/0008-network-ownership.md` 参照。

## M2-a XPC ゲート結果 — **PASS (2026-06-13)**

S5-4 で未実証だった「プロセス境界越え deserialize → 同一 L2 参加」を M2 で本番経路で実証した。

**実行構成**:
- kanata-netd: launchd LaunchAgent `io.kanata.netd` として起動 (plist に MachServices キー必須)
- クライアント A (PID 8762): `NetdClient()` → Mach service 接続 → blob 受領 → `vmnet_network_create_with_serialization` → VM ブート (192.168.200.10)
- クライアント B (PID 8785): `NetdClient()` → Mach service 接続 → blob 受領 → `vmnet_network_create_with_serialization` → VM ブート (192.168.200.11)

**結果**: VM 間 ping 5/5 PASS、0% パケットロス、rtt avg 0.753ms

S5-4 (inproc, rtt ~0.5ms) と同等の結果が独立 2 プロセス間でも得られた。ADR-0008 ゲート条件を満たし **VERIFIED**。

**教訓**: launchd XPC service の plist には `MachServices` キーが必須。省略すると netd のリスナーが `Connection invalid` で失敗し KeepAlive 再起動ループになる。詳細は `docs/adr/0008-network-ownership.md` §実装ノート。

## 技術的観察

- vmnet の subnet reservation はプロセスライフタイムと等しい
- `vmnet_network_copy_serialization` が返す `xpc_object_t` には `NonisolatedInterfaceStrategy` 相当の辞書メタデータが含まれており、バイト列に分解すると失われる
- `vmnet_network_configuration_disable_dhcp` を呼ばないと静的 IP 割り当てが vmnet の DHCP と衝突する可能性がある (S5-4 で合わせて修正)
- `vmnet_network_create_with_serialization` は同一 `xpc_object_t` に対して複数回呼び出せる — ネットワークオーナーが blob を保持・配布する設計が成立する

## 参照

- `Sources/spikes/spike-s5-proc-net/SpikeS5ProcNetMain.swift` (S5-4)
- `Sources/spikes/spike-s5-proc-a/SpikeS5ProcAMain.swift` (S5-1/S5-3)
- `Sources/spikes/spike-s5-proc-b/SpikeS5ProcBMain.swift` (S5-3)
- `/tmp/container-apple/Sources/Services/NetworkVmnet/Server/ReservedVmnetNetwork.swift` (参照実装)
- `/tmp/container-apple/Sources/Services/RuntimeLinux/Server/NonisolatedInterfaceStrategy.swift` (参照実装)
- `docs/spikes/04-shim-liveness.md` §未解決事項
- `docs/adr/0008-network-ownership.md`
