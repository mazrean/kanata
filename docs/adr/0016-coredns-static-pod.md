# ADR-0016 — CoreDNS を GatewayVM コンテナから CP static pod へ移設

- Status: Accepted
- Date: 2026-06-18
- Deciders: mazrean

## Context

現状 CoreDNS は GatewayVM の第2コンテナ(`coredns`, `docker.io/coredns/coredns:1.12.1`)として
起動している。設定ファイル(`Corefile`, `cluster.hosts`)はホスト側
`<runDir>/gateway-coredns/` を virtiofs で GatewayVM にマウントして届ける。

この方式には以下の課題がある:

1. **GatewayVM ライフサイクルへの強結合**: CoreDNS の再起動が GatewayVM (NAT カーネル)の
   再起動を伴う。NAT コンポーネントと DNS コンポーネントの障害ドメインが分離されていない。
2. **责务の混在**: GatewayVM が「NAT / プロキシ」と「DNS」の両責務を持つ。
   ADR-0005(gateway-vm-networking)の設計意図と乖離する。
3. **static pod 機構の未活用**: M16 で CP static pod (etcd/apiserver/cm/scheduler) の
   materialize 機構が整った。CoreDNS を同じ机构に乗せれば manifest 管理が一元化される。

ADR-0014 が定義した CP 固定 IP 予約レンジ(`.4`〜`.9`)は空きがあり、
CoreDNS Pod に `.4` を割り当てる余裕がある。

## Decision

**CoreDNS を独立した CP static pod として起動し、GatewayVM から CoreDNS コンテナを除去する。**

### 1. CoreDNS Pod IP

`podSubnet.4` を `kanata.io/static-pod-ip` アノテーションで固定する。

| 用途 | IP | 備考 |
|---|---|---|
| GatewayVM | `podSubnet.1` | 変更なし |
| kube-apiserver | `podSubnet.2` | 変更なし |
| etcd | `podSubnet.3` | 変更なし |
| **CoreDNS** | **`podSubnet.4`** | 新規 |
| 予約 | `.5`〜`.9` | 未使用 |
| 通常 Pod 動的払い出し | `.10`〜`.254` | 変更なし |

manifest トークン: `{{CP_DNS_IP}}`。
CLI フラグ `--cp-dns-ip`(既定: `podSubnet` から `.4` を導出)で上書き可能。

### 2. 設定ファイル配送方式

ホスト側設定ディレクトリ: `<runDir>/coredns`(既定: `~/.kanata/run/coredns`)

manifest 内の hostPath を `{{COREDNS_CONFIG_DIR}}` トークンで受け取り、
`ControlPlaneStaticPods.materialize()` 時に実際のパスへ展開する。

Corefile の生成責務は `KanataCommand.run()` に移す。
materialize 直後(static pod startPod より前)に
`prepareCoreDNSConfigDir(at: coreDNSConfigDir)` を呼び出し、
`Corefile` と空の `cluster.hosts` を書く。内容は現行 `GatewayVM.prepareCoreDNSConfigDir()`
と同一(hosts plugin + reload 5s + cache + errors + log。forward は引き続き省く)。

`DnsZoneReconciler.applyDNSZone()` の書き込み先は `<runDir>/coredns/cluster.hosts` に変更する。
virtiofs 経由で CoreDNS static pod VM 内の `/etc/coredns/cluster.hosts` に伝播し、
`reload 5s` が自動反映する(M15 で noexec 問題が解決済みの経路)。

### 3. kube-dns (10.96.0.10) → CoreDNS Pod IP への切替

`ProxyReconciler` は現在、kube-dns(`clusterDNS`)宛のクエリを `gatewayIP:53` に
固定 DNAT している。これを `coreDNSIP:53`(podSubnet.4)への固定 DNAT に差し替える。

```
# 移設前
ip daddr 10.96.0.10 udp/tcp dport 53 ct state new dnat to <gatewayIP>:53

# 移設後
ip daddr 10.96.0.10 udp/tcp dport 53 ct state new dnat to <coreDNSIP>:53
```

`ProxyReconciler.init()` に `coreDNSIP: String` パラメータを追加する。
EndpointSlice / Service のマニフェスト変更は不要。

CoreDNS Pod VM は vmnet セグメント内に固定 IP で存在するため、
GatewayVM ルート netns から UDP/TCP 53 ポートへの到達は
ADR-0014 案 B と同じ vmnet セグメント内通信で成立する。

### 4. 起動順序

```
1. podSubnet 確定 (netd 整合)
2. prepareCoreDNSConfigDir(at: <runDir>/coredns)  ← Corefile + cluster.hosts 書き込み
3. ControlPlaneStaticPods.materialize()           ← coredns.yaml を含む 5 本展開
4. GatewayVM.ensureRunning()                      ← CoreDNS コンテナなし(シンプル化)
5. StaticPodSource 開始 → coredns.yaml 検出 → PodController へ
6. PodController → PodRuntime → CoreDNS VM 起動 (IP: podSubnet.4)
```

CoreDNS VM が Ready になるまでの間、kube-dns 宛クエリは DROP されるが、
これは apiserver/etcd Static Pod の起動待ちと同様のパターンであり、
CP Pod は `dnsPolicy: None` を使用しているため DNS ループが生じない。

### 5. 新規 CLI フラグ

| フラグ | 既定値 | 説明 |
|---|---|---|
| `--cp-dns-ip` | `podSubnet.4` から導出 | CoreDNS Pod の固定 IP |
| `--cp-dns-config-dir` | `<runDir>/coredns` | 設定ディレクトリのホスト側パス |
| `--cp-coredns-version` | `1.12.1` | CoreDNS イメージタグ |

### 6. 変更ファイル一覧

| ファイル | 変更内容 | 担当 |
|---|---|---|
| `Sources/ControlPlane/Resources/control-plane/coredns.yaml` | 新規作成 | manifest-eng |
| `Sources/ControlPlane/ControlPlaneStaticPods.swift` | `Parameters` 拡張, `templateNames` に `"coredns"` 追加 | manifest-eng |
| `Sources/kanata/KanataCommand.swift` | CLI フラグ 3 本追加, `prepareCoreDNSConfigDir` 呼び出し追加, materialize パラメータ更新, `ProxyReconciler` 初期化更新 | manifest-eng / routing-eng |
| `Sources/GatewayVM/GatewayVM.swift` | CoreDNS コンテナ削除, `prepareCoreDNSConfigDir` 削除, `applyDNSZone` の configDir 変更 | gateway-eng |
| `Sources/PodRuntime/PodRuntimeImpl.swift` | `reattachGateway` の containers から `coredns` 削除 | gateway-eng |
| `Sources/GatewayVM/ProxyReconciler.swift` | `init()` に `coreDNSIP` パラメータ追加, DNAT 先変更 | routing-eng |

詳細な変更指示は `docs/design/coredns-static-pod.md` §6 を参照。

## Consequences

- GatewayVM の責務が「NAT / プロキシ」に限定され、DNS 障害の影響が分離される。
- CoreDNS の manifest が `ControlPlaneStaticPods` で管理され、バージョン整合が自動化される。
- CoreDNS VM 起動完了前(起動シーケンス中)は DNS が一時的に利用不可となる。
  CP Pod は `dnsPolicy: None` のため影響なし。通常 Pod は timeout/retry で自然回復する。
- `ProxyReconciler` の `gatewayIP` パラメータは引き続き他の ClusterIP Service のプロキシに
  使われる。DNS 専用の `coreDNSIP` を分離したことで各パラメータの責務が明確になる。
- virtiofs の hostPath マウントは GatewayVM での CoreDNS(M15 で noexec 解消確認済み)と
  同じ機構を使うため、新たな未実証リスクはない。
- `applyDNSZone` の書き込み先パスが `<runDir>/gateway-coredns` から `<runDir>/coredns` へ変わる。
  kanata 再起動時に古いディレクトリが残っても CoreDNS static pod は参照しないため、
  移行時の副作用はない。
