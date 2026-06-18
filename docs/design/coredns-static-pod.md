# 設計: CoreDNS static pod 移設

- Date: 2026-06-18
- Status: Confirmed
- Milestone: M18 (予定)
- 関連 ADR: ADR-0016-coredns-static-pod.md

---

## 概要

CoreDNS を GatewayVM の第2コンテナ(virtiofs 経由)から、CP static pod 機構
(`ControlPlaneStaticPods`) に乗せた独立 Pod へ移設する。

移設により:
- GatewayVM の責務が「NAT / プロキシ」に限定される(DNS 依存が消える)
- CoreDNS の再起動がゲートウェイ VM のライフサイクルに非依存になる
- manifest がバイナリに埋め込まれ、バージョン整合が自動的に保たれる

---

## 1. CoreDNS Pod IP

| 用途 | IP | 備考 |
|---|---|---|
| GatewayVM | `podSubnet.1` | vmnet ブリッジ GW (変更なし) |
| kube-apiserver | `podSubnet.2` | `kanata.io/static-pod-ip` で固定 (変更なし) |
| etcd | `podSubnet.3` | `kanata.io/static-pod-ip` で固定 (変更なし) |
| **CoreDNS (新規)** | **`podSubnet.4`** | `kanata.io/static-pod-ip` で固定 |
| 予約 (CP 拡張用) | `.5`〜`.9` | 未使用 |
| 通常 Pod 動的払い出し | `.10`〜`.254` | PodRuntimeImpl 動的割当 |

manifest 内でのトークン名: `{{CP_DNS_IP}}`

KanataCommand.swift で `podSubnet.4` を既定値として導出する
(例: podSubnet=`192.168.200.0` → `192.168.200.4`)。
CLI フラグ `--cp-dns-ip` で上書き可能にする。

---

## 2. CoreDNS manifest (coredns.yaml) と config dir の配送方式

### 2-1. manifest トークン一覧

`coredns.yaml` に追加するトークン:

| トークン | 値の例 | 内容 |
|---|---|---|
| `{{CP_DNS_IP}}` | `192.168.200.4` | CoreDNS Pod の固定 IP |
| `{{COREDNS_CONFIG_DIR}}` | `~/.kanata/run/coredns` | ホスト側設定ディレクトリのパス |
| `{{K8S_VERSION}}` | `v1.36.0` | (既存) |

### 2-2. ホスト側設定ディレクトリ

既定パス: `~/.kanata/run/coredns`
(runDir 配下。`runDir` のデフォルト `~/.kanata/run` + `/coredns`)

manifest 内では `hostPath.path: {{COREDNS_CONFIG_DIR}}` として展開される。
Swift 側では `coreDNSConfigDir` パラメータとして `ControlPlaneStaticPods.Parameters` に追加し、
`KanataCommand` の `--cp-dns-config-dir` フラグ(既定: `<runDir>/coredns`)で上書きできる。

### 2-3. Corefile の生成タイミングと責務

| フェーズ | 担当 | 処理 |
|---|---|---|
| kanata 起動時 (materialize) | `ControlPlaneStaticPods.materialize()` | `coredns.yaml` を展開するだけ。Corefile は生成しない |
| GatewayVM 起動前 | `GatewayVM.ensureRunning()` が現在呼ぶ `prepareCoreDNSConfigDir()` | この呼び出しを **CoreDNS static pod 向けへ移設する** |
| static pod 起動前 | `KanataCommand.run()` (materialize 直後) | **`prepareCoreDNSConfigDir(at: coreDNSConfigDir)`** を呼び出し Corefile と空の `cluster.hosts` を書く |
| DNS ゾーン更新時 | `DnsZoneReconciler.applyDNSZone()` | `<coreDNSConfigDir>/cluster.hosts` をアトミック書き換え (変更なし) |

Corefile の内容は `GatewayVM.prepareCoreDNSConfigDir()` が現在生成するものと同一
(hosts plugin + reload 5s + cache + errors + log)。
forward は引き続き省く(ADR-0011 の知見)。

```
. {
    hosts /etc/coredns/cluster.hosts {
        ttl 30
        reload 5s
    }
    cache 30
    errors
    log . {class error}
}
```

### 2-4. coredns.yaml の概略

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: coredns
  namespace: kube-system
  annotations:
    kanata.io/static-pod: "true"
    kanata.io/static-pod-ip: "{{CP_DNS_IP}}"
spec:
  containers:
  - name: coredns
    image: docker.io/coredns/coredns:{{K8S_VERSION}}
    # distroless のため sh なし。Corefile は hostPath 経由で存在する。
    command: ["/coredns", "-conf", "/etc/coredns/Corefile"]
    volumeMounts:
    - name: coredns-config
      mountPath: /etc/coredns
  volumes:
  - name: coredns-config
    hostPath:
      path: {{COREDNS_CONFIG_DIR}}
      type: DirectoryOrCreate
  restartPolicy: Always
```

> `docker.io/coredns/coredns` のタグには K8s と無関係のバージョンを使うため、
> `{{K8S_VERSION}}` は CoreDNS 用のトークン `{{COREDNS_VERSION}}` に分離すること。
> 既定値: `1.12.1`。CLI フラグ: `--cp-coredns-version`。

### 2-5. GatewayVM の変更

`GatewayVM.swift` から以下を **削除**:
- `coreDNSContainerID` コンテナの `ContainerSpec`
- `coreDNSVolumeName` / `coreDNSMountPath` 定数
- `coreDNSConfigDirName` 定数
- `prepareCoreDNSConfigDir(at:)` メソッド (→ 移植先: `ControlPlaneStaticPods` または `KanataCommand`)
- `startPod` の `volumes` から `VolumeSpec(name: coreDNSVolumeName, hostPath: configDir)`

`GatewayControl.applyDNSZone()` プロトコルメソッドは **残す**。
`GatewayVM.applyDNSZone()` の実装は、`configDir` パスを `<runDir>/coredns`
(CoreDNS static pod 側の config dir) に付け替えて書き続ける。

---

## 3. kube-dns (10.96.0.10) → CoreDNS Pod IP への切替

### 3-1. 現状

`ProxyReconciler.buildNftRuleset()` は `clusterDNS`(デフォルト `10.96.0.10`) の
ClusterIP を持つ Service を検出したとき、endpoint ベース DNAT を生成せず、
`gatewayIP:53`(GatewayVM の IP) への固定 DNAT を生成する。

```
ip daddr 10.96.0.10 udp dport 53 ct state new dnat to <gatewayIP>:53
ip daddr 10.96.0.10 tcp dport 53 ct state new dnat to <gatewayIP>:53
```

GatewayVM 内の CoreDNS が `:53` でリッスンしているため、クエリが届く。

### 3-2. 移設後の経路

CoreDNS static pod の IP(`podSubnet.4`) が直接ロジカル宛先になる。
CoreDNS VM は vmnet セグメント内にあり、kanata ホスト(Mac)から TCP/UDP 到達が成立する
(ADR-0014 案 B の根拠と同じ経路)。

nft DNAT の書き換え:

```
# 移設後
ip daddr 10.96.0.10 udp dport 53 ct state new dnat to <coreDNSIP>:53
ip daddr 10.96.0.10 tcp dport 53 ct state new dnat to <coreDNSIP>:53
```

### 3-3. 変更点

`ProxyReconciler.init()` に `coreDNSIP: String` パラメータを追加し、
DNAT 先を `gatewayIP` から `coreDNSIP` に差し替える。

`KanataCommand.run()` の `ProxyReconciler` 初期化箇所を更新:
```swift
ProxyReconciler(
    gatewayControl: gatewayVM,
    clusterDNS: "10.96.0.10",
    coreDNSIP: coreDNSIP,   // 追加 (podSubnet.4 から導出)
    logger: ...
)
```

EndpointSlice の変更は不要。kube-dns Service の endpoint は変更せず、
nft DNAT が CoreDNS Pod IP へクエリを転送する。

---

## 4. 起動順序と bootstrap

```
kanata 起動
  │
  ├─ 1. podSubnet 確定 (netd 整合)
  │
  ├─ 2. prepareCoreDNSConfigDir(at: coreDNSConfigDir)
  │      Corefile と空の cluster.hosts を書く
  │      (static pod 起動前にホスト側ファイルを確保)
  │
  ├─ 3. ControlPlaneStaticPods.materialize(into: cpManifestDir, parameters: ...)
  │      coredns.yaml を含む 5 本を展開
  │
  ├─ 4. GatewayVM.ensureRunning()  ← CoreDNS コンテナ削除後はシンプル化
  │
  ├─ 5. StaticPodSource 開始 → coredns.yaml を検出 → PodController へ
  │
  └─ 6. PodController → PodRuntime → CoreDNS VM 起動 (IP: podSubnet.4)
           virtiofs で /etc/coredns → <coreDNSConfigDir> をマウント
```

### 注意点

- **CoreDNS VM 起動完了前に ProxyReconciler が nft ルールを適用する可能性がある。**
  これは既存の CP Pod (apiserver/etcd)と同様の状況。CoreDNS Pod がまだ起動していない間は
  DNS クエリが DROP されるが、CoreDNS VM が Ready になれば自然に回復する。
  `dnsPolicy: ClusterFirst` の通常 Pod は timeout → retry するため、問題は限定的。

- **GatewayVM 起動前に** `prepareCoreDNSConfigDir` を呼ぶ必要はなくなる
  (CoreDNS は GatewayVM とは別の static pod VM になるため)。
  ただし、virtiofs は `startPod` 時点のディレクトリスナップショットをマウントするため、
  CoreDNS Pod の `startPod` より前にディレクトリとファイルを用意しておく必要がある。
  `prepareCoreDNSConfigDir` は materialize と同じフェーズ (ステップ 2) に実行する。

---

## 5. 影響範囲と回帰リスク

### 影響範囲

| コンポーネント | 変更内容 | リスク |
|---|---|---|
| `Sources/ControlPlane/Resources/control-plane/coredns.yaml` | 新規追加 | 低 — manifest 追加のみ |
| `Sources/ControlPlane/ControlPlaneStaticPods.swift` | `templateNames` に `"coredns"` 追加、`Parameters` に `coreDNSConfigDir`, `coreDNSVersion`, `coreDNSIP` 追加 | 低 |
| `Sources/kanata/KanataCommand.swift` | `--cp-dns-ip`, `--cp-dns-config-dir`, `--cp-coredns-version` フラグ追加、`prepareCoreDNSConfigDir` 呼び出し追加、`ProxyReconciler` 初期化変更 | 中 — 既存フラグ群に倣うパターン |
| `Sources/GatewayVM/GatewayVM.swift` | CoreDNS コンテナ削除、`prepareCoreDNSConfigDir` 削除、`applyDNSZone` の configDir パス変更 | 中 — GatewayVM の Pod 構成変更 |
| `Sources/GatewayVM/ProxyReconciler.swift` | DNAT 先を `gatewayIP` から `coreDNSIP` パラメータへ変更 | 低 — 局所的な変更 |
| `Sources/PodRuntime/PodRuntimeImpl.swift` | `reattachGateway` 内の `coredns` ContainerSpec 削除 | 低 |

### 回帰リスク

| リスク | 内容 | 緩和策 |
|---|---|---|
| CoreDNS VM ↔ ホスト TCP 疎通 | podSubnet.4 の VM への UDP/TCP が GatewayVM 経由と同様に到達するか | ADR-0014 案B と同じ vmnet 経路。M13 e2e で apiserver(podSubnet.2)が実証済み |
| virtiofs noexec | CoreDNS static pod の virtiofs hostPath マウントが実行可能か | GatewayVM の CoreDNS virtiofs は既に noexec なし(M15 調査済み) |
| DNS 未解決期間 | CoreDNS VM 起動完了前に Pod が DNS を要求する場合 | timeout/retry で自然回復。CP Pod は dnsPolicy=None 推奨 |
| M14 probe in-VM | probe は VM 内から exec するため DNS 依存なし。影響なし | — |
| M12 node identity | kubelet の node cert は DNS 非依存。影響なし | — |
| GatewayVM 回復 (recoverPods) | reattachGateway の ContainerSpec から coredns を削除する必要あり | PodRuntimeImpl.swift の修正対象に明記 |
| `applyDNSZone` の configDir パス | 移設後は `<runDir>/coredns` を書く。GatewayVM は直接書く経路のまま | configDir 変数の差し替えのみ。ロジック変更なし |

---

## 6. ファイル単位の変更指示 (実装担当割り当て)

### manifest-eng (タスク #2 担当)

**責務**: coredns.yaml 埋め込み・manifest 拡張・CLI フラグ追加・`prepareCoreDNSConfigDir` 移設

| ファイル | 変更内容 |
|---|---|
| `Sources/ControlPlane/Resources/control-plane/coredns.yaml` | 新規作成。`{{CP_DNS_IP}}`, `{{COREDNS_CONFIG_DIR}}`, `{{COREDNS_VERSION}}` トークンを含む manifest |
| `Sources/ControlPlane/ControlPlaneStaticPods.swift` | `Parameters` に `coreDNSIP: String`, `coreDNSConfigDir: String`, `coreDNSVersion: String` フィールド追加。`render()` にトークン置換追加。`templateNames` に `"coredns"` 追加 |
| `Sources/kanata/KanataCommand.swift` | `--cp-dns-ip`(既定: `podSubnet.4`), `--cp-dns-config-dir`(既定: `<runDir>/coredns`), `--cp-coredns-version`(既定: `1.12.1`) フラグ追加。`materialize()` 呼び出しに新パラメータを渡す。materialize 後に `prepareCoreDNSConfigDir(at: coreDNSConfigDir)` を呼び出す(呼び出し先は GatewayVM または新規ヘルパ関数) |

`prepareCoreDNSConfigDir` の移植先: `KanataCommand` に `private func prepareCoreDNSConfigDir(at: String) throws` として inline 定義する (GatewayVM からロジックをコピー。Corefile 内容は同一)。

### gateway-eng (タスク #3 担当)

**責務**: GatewayVM から CoreDNS を除去し、cluster.hosts 書き込み先を新 config dir へ切替

| ファイル | 変更内容 |
|---|---|
| `Sources/GatewayVM/GatewayVM.swift` | `coreDNSContainerID`, `coreDNSVolumeName`, `coreDNSMountPath`, `coreDNSConfigDirName` 定数削除。`prepareCoreDNSConfigDir()` メソッド削除。`startPod` の containers 配列から CoreDNS `ContainerSpec` 削除。volumes 配列から `VolumeSpec(name: coreDNSVolumeName, ...)` 削除。`applyDNSZone()` の `configDir` を `"\(runDir)/coredns"` に変更 (固定文字列、または init パラメータで注入) |
| `Sources/PodRuntime/PodRuntimeImpl.swift` | `reattachGateway()` の containers 配列から `ContainerSpec(name: "coredns", ...)` 削除 |

### routing-eng (タスク #4 担当)

**責務**: nft DNAT の向き先を CoreDNS Pod IP へ切替

| ファイル | 変更内容 |
|---|---|
| `Sources/GatewayVM/ProxyReconciler.swift` | `init()` のパラメータ `coreDNSIP: String` を追加(既定: `gatewayIP` から変更)。DNAT ルール生成箇所の `\(gatewayIP):53` を `\(coreDNSIP):53` に差し替え。ヘッダコメントの DNS 特別扱い説明を更新 |
| `Sources/kanata/KanataCommand.swift` | `ProxyReconciler` 初期化に `coreDNSIP: coreDNSIP` を渡す |

---

## 7. 設計の確定事項まとめ

| 項目 | 確定値 |
|---|---|
| CoreDNS Pod IP | `podSubnet.4` (例: `192.168.200.4`) |
| manifest トークン (IP) | `{{CP_DNS_IP}}` |
| manifest トークン (config dir) | `{{COREDNS_CONFIG_DIR}}` |
| config dir 既定パス | `<runDir>/coredns` (= `~/.kanata/run/coredns`) |
| CLI フラグ (IP) | `--cp-dns-ip` |
| CLI フラグ (config dir) | `--cp-dns-config-dir` |
| CLI フラグ (CoreDNS バージョン) | `--cp-coredns-version` |
| CoreDNS イメージ既定 | `docker.io/coredns/coredns:1.12.1` |
| Corefile 生成タイミング | kanata 起動時 materialize 直後 (static pod 起動前) |
| Corefile 生成責務 | `KanataCommand.prepareCoreDNSConfigDir(at:)` |
| DnsZoneReconciler の書き込み先 | `<runDir>/coredns/cluster.hosts` (変更なし、パスのみ変更) |
| nft DNAT 先 | `ProxyReconciler` の `coreDNSIP` パラメータ (`podSubnet.4`) |
| EndpointSlice 変更 | 不要 |
