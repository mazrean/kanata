# ADR-0008 — VmnetNetwork 所有: ネットワークオーナープロセスが C API で作成・raw xpc_object_t を shim に配布

- Status: Accepted — **M2-a XPC ゲート VERIFIED (2026-06-13)**
- Date: 2026-06-13
- Deciders: mazrean

## Context

ADR-0004 (シムプロセス方式) では「クロスプロセス VmnetNetwork 共有は未検証 (M1 送り)」
として宿題が残っていた。S5 スパイク (`docs/spikes/05-cross-process-vmnet.md`) で
4つのアプローチを実証し、S5-4 で成功した。

### S5 スパイク実証結果

| 案 | 判定 | 根拠 |
|---|---|---|
| S5-1: 独立 VmnetNetwork + 同一サブネット指定 | FAIL | `vmnet_network_create` が VMNET_FAILURE — subnet reserve 競合 |
| S5-2: containerization 経由 serialization | 不可 | `VmnetNetwork.reference` が `private` |
| S5-3: C API 直接 + serialization blob ファイル渡し | FAIL | xpc_object_t のバイト列分解・再構築で L2 共有失敗 |
| S5-4: apple/container 忠実再現 (disable_dhcp + raw xpc_object_t) | **PASS (inproc)** | **同一プロセス内**で raw xpc_object_t を 2 回 deserialize → VM 間 ping 5/5 PASS (rtt ~0.5ms) |

**S5-4 の証拠範囲**: S5-4 は同一プロセス内での検証。kanata-netd → pod-shim 間の**実 XPC 接続越しの raw xpc_object_t 転送は未実証**。本番の根拠は「apple/container が同構造で本番出荷している」上流実績のみ。実 XPC 越しの動作は M2 の kanata-netd 統合テストで検証する。

### S5-4 で確認した成立条件

1. `vmnet_network_configuration_disable_dhcp(config)` を呼ぶ
2. `vmnet_network_copy_serialization` の戻り値 (`xpc_object_t`) を **そのまま** `vmnet_network_create_with_serialization` に渡す (バイト列に分解・再構築しない)
3. ネットワークオーナープロセスが `vmnet_network_ref` を所有し続ける (プロセスが生存している間は L2 が維持される)

### apple/container との対応

apple/container (2026) がこのアーキテクチャで本番出荷している:
- `ReservedVmnetNetwork.swift`: vmnet C API で作成 + `vmnet_network_copy_serialization` で raw xpc_object_t を取得し保持
- `NetworkHarness.swift`: `xpc_dictionary_set_value(reply, "additionalData", refObject)` で raw xpc_object_t を XPC リプライに同梱
- `NonisolatedInterfaceStrategy.swift`: `vmnet_network_create_with_serialization(additionalData.underlying, &status)` で ref を復元 → `NATNetworkInterface(reference:)` で VM にアタッチ

## Decision

**ネットワークオーナープロセス (kanata-netd 相当) + shim への raw xpc_object_t 配布**

```
kanata → kanata-netd (VmnetNetwork 所有、常駐)
    │       vmnet C API: vmnet_network_create (VMNET_SHARED_MODE, disable_dhcp)
    │       vmnet_network_copy_serialization → raw xpc_object_t を保持
    │
    ├── pod-shim-1 が XPC で raw xpc_object_t を要求
    │       vmnet_network_create_with_serialization(raw_xpc_obj)
    │       → NATNetworkInterface(reference:) で VM ブート
    │
    └── pod-shim-2 が XPC で raw xpc_object_t を要求
            vmnet_network_create_with_serialization(raw_xpc_obj)
            → NATNetworkInterface(reference:) で VM ブート
```

**重要: xpc_object_t の取り扱い**
- `vmnet_network_copy_serialization` の戻り値は `XPC_TYPE_DICTIONARY` であり、バイト列に変換せずそのまま配布する
- XPC 接続経由で渡す場合は `xpc_dictionary_set_value(reply, key, rawXpcObj)` を使う
- バイト列に分解 (`xpc_dictionary_get_data`) して再構築 (`xpc_dictionary_create_empty` + `xpc_dictionary_set_data`) すると同一 L2 に参加できない (S5-3 の失敗原因)

## Consequences

### 正

- S5-4 (inproc) で VM 間 ping 5/5 PASS を確認。同一プロセス内での動作は実証済み
- apple/container が同一アーキテクチャ (XPC 経由 raw xpc_object_t 配布) を本番出荷している — 上流実績
- shim プロセスは kanata-netd から raw xpc_object_t を受け取るだけでよい — シンプル
- `vmnet_network_create_with_serialization` を同一 xpc_object_t に対して複数回呼び出せる (S5-4 で実証)

### 負 (既知のトレードオフ)

- **kanata-netd が SPOF**: kanata-netd が crash するとノード全 Pod のネットワークが消滅する。apple/container も同じ設計で出荷しており、設計上受け入れられるトレードオフ
- kanata-netd の再起動で vmnet_network_ref が解放されると既存 shim は再接続して新しい ref を取り直す必要がある

### M2 必須検証ゲート — **VERIFIED (2026-06-13)**

**launchd Mach service (io.kanata.netd) + 独立 2 クライアントプロセスで実証済み。**

実行環境:
- kanata-netd: launchd LaunchAgent として起動 (MachServices: io.kanata.netd)
- クライアント A: PID 8762 — NetdClient() → blob 受領 → vmnet_network_create_with_serialization → VM ブート
- クライアント B: PID 8785 — NetdClient() → blob 受領 → vmnet_network_create_with_serialization → VM ブート
- VM 間 ping: 5/5 PASS、0% パケットロス、rtt avg 0.753ms

実証された核心: **別プロセスが deserialize した vmnet_network_ref が同一 L2 に参加できる。**
xpc-gate ゲート実行日: 2026-06-13

## 実装ノート

### launchd XPC service の plist に MachServices キーが必須

kanata-netd を launchd LaunchAgent として登録する際、plist に **`MachServices` キーが必須**。
省略すると launchd がサービス名 (`io.kanata.netd`) を予約しないため、
netd 自身のリスナー作成が `Connection invalid` で失敗し KeepAlive で再起動ループに陥る。
クライアント側の接続も同様に `Connection invalid` で失敗する。

```xml
<key>MachServices</key>
<dict>
    <key>io.kanata.netd</key>
    <true/>
</dict>
```

この設定がないと「XPC リスナーが作れない → KeepAlive で再起動 → 同じ失敗を繰り返す」
という症状になる。症状だけ見るとクライアント側の問題に見えるが、原因は plist 側にある。

## 実証データ

S5 スパイク全テスト結果: `docs/spikes/05-cross-process-vmnet.md`

| 検証項目 | 結果 |
|---|---|
| S5-1: 同一サブネット指定で 2 つ目の VmnetNetwork 作成 | FAIL (VMNET_FAILURE) |
| S5-2: containerization の VmnetNetwork.reference アクセシビリティ | private — 不可 |
| S5-3: C API serialization blob 再構築渡し + NATNetworkInterface | FAIL (L2 共有失敗) |
| S5-4: disable_dhcp + raw xpc_object_t 直接渡し + NATNetworkInterface | **PASS (ping 5/5, rtt ~0.5ms)** |
| vmnet_network_configuration_disable_dhcp の必要性 | 必要 (apple/container と同様) |
| raw xpc_object_t を複数回 vmnet_network_create_with_serialization に渡せるか | 可能 (S5-4 で実証) |
| **M2-a XPC ゲート: 実プロセス境界越え deserialize → 2VM → ping** | **PASS (2026-06-13, PID 8762/8785, ping 5/5, rtt avg 0.753ms)** |
