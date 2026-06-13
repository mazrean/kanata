# ADR-0011 — ゲートウェイ VM: netns 方式と GatewayControl プロトコル

- Status: Accepted
- Date: 2026-06-13
- Deciders: mazrean

## Context

ADR-0005 でゲートウェイ VM (NAT カーネル + masquerade) の採用を決定した。
実装フェーズ G1 では以下の 2 点を決定する必要があった。

1. **G1a: nft / sysctl をどの network namespace で実行するか**
   - ゲートウェイ VM 内のコンテナ (`nicolaka/netshoot`) を使って nft を呼ぶ際、
     そのコンテナが専用 netns を持つのか、VM ルート netns を共有するのかが不明だった。
   - 専用 netns であれば `ip netns exec` や `nsenter` が必要になり、
     VM ルート netns を共有するなら `execInContainer` で直接 nft を叩ける。

2. **GatewayControl プロトコルの設計**
   - ProxyReconciler (G2) や DNSZone generator (G3b) がゲートウェイ VM と通信する
     インタフェースをどう定義するか。

### G1a 調査結果

`LinuxContainer.swift:416` (containerization ライブラリ) の namespace リストを確認した:

```swift
var namespaces = [
    .ipc,
    .mount,
    .pid,
    .uts,
]
```

`.network` が含まれていない。すなわち `LinuxContainer` は **VM ルート netns を共有する**。
`execInContainer` で実行したコマンドは VM ルート netns に直接作用する。

これにより:
- `nsenter` / `ip netns exec` は不要
- nft テーブル・sysctl 変更は `execInContainer("sh", "-c", "...")` で直接適用できる
- ゲートウェイ VM に専用 "host-network" コンテナを用意する必要はない

## Decision

### G1a: VM ルート netns 直叩き方式を採用

ゲートウェイ VM のコンテナ (`gw`, `nicolaka/netshoot`) は VM ルート netns を共有する。
nft / sysctl / ip コマンドは `GatewayVM.execInContainer` 経由で直接 VM ルート netns に適用する。

採用理由:
- containerization の `LinuxContainer` が `.network` namespace を作成しない (実装が保証)
- 余分な namespace 操作レイヤーを挟まないため、シンプルで障害点が少ない

### GatewayControl プロトコル

```swift
public protocol GatewayControl: Actor {
    func ensureRunning() async throws
    func applyNftRuleset(_ ruleset: String) async throws
    func applyDNSZone(_ zoneData: String) async throws
}
```

- `ensureRunning()`: ゲートウェイ VM の起動・idempotent な冪等起動。内部で NAT カーネル確認、
  vminit/netshoot image pull、vmnet 復元、LinuxPod 起動、ip_forward 有効化、
  nft ベーステーブル投入を行う。
- `applyNftRuleset(String)`: ProxyReconciler (G2) からの nft ルールセット全文を受け取り
  `nft -f -` で適用する。失敗時はベーステーブルにフォールバック。
- `applyDNSZone(String)`: CoreDNS ゾーンデータを受け取る (G3b 実装)。

### ゲートウェイ VM の構成

| 項目 | 値 |
|---|---|
| カーネル | `linux-6.18.5-kanata-nat` (`.artifacts/nat-kernel/vmlinux`) |
| ベース image | `docker.io/nicolaka/netshoot:latest` |
| コンテナ ID | `gw` (static) |
| gateway IP | podSubnet の `.1` アドレス (例: `192.168.210.1`) |
| nft テーブル名 | `kanata_proxy` (ProxyReconciler が管理) |

### 却下した代替案

- **専用 netns コンテナ方式**: `LinuxContainer` が `.network` を作成しないため不要。
  もし上流の containerization が将来 `.network` を追加した場合は再検討が必要。
- **Mac userspace proxy**: ADR-0005 で X1 として却下済み。

## Consequences

- `execInContainer` で VM ルート netns に直接 nft/sysctl を適用できる前提でコードが書かれている。
  containerization ライブラリが `LinuxContainer` に `.network` namespace を追加した場合、
  `GatewayVM.applyNftRuleset` / `ensureRunning` のコマンド実行パスを見直す必要がある。
- `GatewayControl` プロトコルにより、ProxyReconciler と DNS ゾーンジェネレータは
  GatewayVM の実装詳細から切り離されテスタブルになる (StubGatewayControl によるユニットテスト)。
- ゲートウェイ VM は kanata プロセス起動時に 1 回だけ `ensureRunning` を呼び、
  以後は `applyNftRuleset` / `applyDNSZone` で設定を更新する冪等方式。
- NAT カーネルが存在しない場合 (`!FileManager.default.fileExists(atPath: natKernelPath)`) は
  ゲートウェイ VM を起動しない。ClusterIP / DNS は未対応になるが Pod 自体は動作し続ける。

## M7 MVP スコープと繰り延べ

### M7 (MVP) に含むもの

| 機能 | 担当 | 実装場所 |
|---|---|---|
| ゲートウェイ VM ブート (NAT カーネル + ip_forward + nft ベーステーブル) | vm-track (G1) | `GatewayVM.swift` |
| Service/EndpointSlice watch (cluster-wide, resync 5 分) | k8s-track (G2) | `ServiceInformer.swift`, `EndpointSliceInformer.swift` |
| ClusterIP DNAT + masquerade (ProxyReconciler) | k8s-track (G2) | `ProxyReconciler.swift` |
| type=ClusterIP の Service のみ対応 | k8s-track (G2) | - |
| Ready endpoint のみ採用 / numgen random ロードバランス | k8s-track (G2) | `ProxyReconciler.swift` |
| CoreDNS 起動 + resolv.conf 注入 (dnsPolicy=ClusterFirst) | vm-track (G3a) | `GatewayVM.swift` |
| DNS ゾーン生成 (`<svc>.<ns>.svc.cluster.local` A レコード) | k8s-track (G3b) | `DnsZoneReconciler.swift` |
| kube-dns (10.96.0.10) の DNAT | ProxyReconciler が自動包含 | `ProxyReconciler.swift` |

### 明示的に M8 以降へ繰り延べたもの

| 機能 | 理由 |
|---|---|
| NodePort / LoadBalancer / ExternalName Service | M7 は ClusterIP に限定。追加時は ProxyReconciler を拡張 |
| sessionAffinity | nft `ct` モジュールが必要。追加工数が大きい |
| headless Service | DNS が A レコード配列を返す必要がある。CoreDNS `kubernetes` plugin への移行時に対応 |
| Topology Aware Routing / trafficPolicy=Local | M7 では全 endpoint を均等分散 |
| SRV レコード / PTR レコード | `file` plugin + 適切なゾーンファイルへの移行時に対応 |
| CSR ローテーション | ADR-0001 で M8 へ繰り延べ済み |
| ゲートウェイ VM の HA 冗長化 | M7 は単一 VM。HA は将来 ADR で検討 |
| CoreDNS `kubernetes` plugin への移行 | M7 は file/hosts plugin で MVP。apiserver 認証情報不要の現方式を先行 |
| ゲートウェイ VM 丸ごと再起動後の setupGateway 再実行 | virtiofs マウント済み Corefile で自律起動するためクラッシュループは解消。performRestart 後の setupGateway 再実行は M8 以降で検討 |
| numgen random の偏り調査 | M7 では `numgen inc`(決定的 round-robin)を採用。ゲートウェイ VM(最小 NAT カーネル)の低エントロピー環境で `numgen random` が常に index 0 を返す事象を確認。RNG 分散が必要な場合は将来カーネル RNG 初期化(`/dev/urandom` seeding 等)を調査する |
| nft LB の mark ベース 2 段 DNAT | `dnat to numgen map {...}` 形式は ct state new 付きでも per-connection 分散しない(spike-gw-diag test2 実測: 20 flow 全 backend-a)。`numgen inc → meta mark → mark 別 dnat` の 2 段方式(test1 で 5/5 分散確認)を採用。N+1 ルール: `ct state new meta mark set numgen inc mod N` + `ct state new meta mark <i> dnat to <ep_i>` × N。mark set を先に配置することで同一 prerouting チェーン内で mark が見える。単一 endpoint は `ct state new dnat to <ep>` のみ(mark 不要) |
| musl の bare FQDN 解決制約 | ndots:5 は K8s 標準で正しい。musl(Alpine/curlimages)の getaddrinfo は 4 ドット bare FQDN を search-append して NXDOMAIN になり、絶対名へフォールスルーしない。実 K8s Alpine Pod でも同様。kanata の DNS 実装は正しい(nslookup・末尾ドット・glibc はすべて解決)。e2e T3 は短縮名 curl(実アプリの一般用法)+ nslookup で FQDN レコード存在確認に変更 |

## G8: gw コンテナ軽量化 (2026-06-14)

### 問題

`nicolaka/netshoot:latest` (~600MB) の pull / rootfs 展開が ~2.5 分かかり、ゲートウェイ boot を律速・不安定化していた。

### 案A (alpine + boot 時 apk add) が不可だった理由

ゲートウェイ VM は `NATNetworkInterface` が default route を `.1`(自分自身)に設定するため、外部インターネットに到達できない。`apk add` が 8.8.8.8 / alpine mirror に到達できず、60s リトライしても `nft` が使用可能にならなかった。

### 採用案: 案B — nft 焼込みイメージを local import

| 項目 | 値 |
|---|---|
| gw イメージ | `docker.io/kanata/gateway:latest` (ローカルビルド) |
| ベース | `alpine:3.21` |
| 焼込みパッケージ | `nftables iproute2 netcat-openbsd` (sysctl は busybox 内蔵) |
| ビルド手順 | `make build-gw-image` → `.artifacts/gw-image/` に OCI Layout 形式で出力 |
| import 経路 | `GatewayVM.ensureRunning` → `ImageStore.load(from: .artifacts/gw-image)` |
| shim の pull | `store.get(reference:)` でキャッシュヒット → network pull スキップ |
| gw コマンド | `["sleep", "infinity"]` (apk 不要) |
| tooling ready 確認 | `nft list ruleset` 成功まで最大 10s (2s×5回) |

**ビルド方法**: `docker buildx build --builder oci-builder --platform linux/arm64 --output type=oci,dest=.tar` で OCI tar を出力し展開。`docker-container` ビルダーが必要 (標準 `docker` driver は OCI exporter 非対応)。

**イメージ参照名の復元**: OCI Layout の `index.json` manifest に `io.containerd.image.name: docker.io/kanata/gateway:latest` annotation が付くため、`store.load()` が正しい参照名を復元できる。

**e2e 前提**: `e2e-m7` ターゲットで `.artifacts/gw-image/` の存在確認を追加。`make build-gw-image` を事前実行必須。

## CoreDNS forward 削除 (T3 修正, 2026-06-14)

**現象**: nslookup は成功するが curl が exit 6(DNS 解決失敗)。

**根因**: `Corefile` の `forward . 8.8.8.8 1.1.1.1` + `fallthrough`。curl/musl は `ndots:5` + search ドメインで複数クエリを投げる。hosts にヒットしない名前が `forward` で 8.8.8.8 に転送されるが、ゲートウェイ VM の default route は `.1`(自分自身)のため外部に到達不可 → タイムアウト → curl が解決を諦める。

**修正**: `forward . 8.8.8.8 1.1.1.1` と `fallthrough` を削除。hosts に無い名前は即 NXDOMAIN を返すため musl の search 反復が速く完了し、FQDN(hosts にある)への到達が保証される。

**制約**: ゲートウェイ CoreDNS は cluster DNS 専用になる(外部名前解決不可)。これは M8 エグレス課題と同根。M7 スコープには影響しない。
