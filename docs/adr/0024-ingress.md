# ADR-0024 — Ingress の実現 (Ingress Controller + LoadBalancer VIP + host port-forward)

- Status: Accepted (2026-06-21 実装完了)
- Date: 2026-06-21
- Deciders: mazrean
- 関連: ADR-0005 (gateway VM networking), ADR-0011 (gateway netns), ADR-0021 (multi-cluster), ADR-0023 (virtual multi-node)

## Context

kubeapplet で HTTP(S) Ingress を使いたい。ただし以下の制約がある。

1. **クラウド LB もクラウドコントローラも無い**。`type=LoadBalancer` Service の `status.loadBalancer.ingress` は
   誰も書き戻さないため、Ingress Controller が Service の外部 IP を参照できない。
2. **ValidatingWebhookConfiguration の CA 検証が未実装**。ingress-nginx は admission webhook を必須とするため
   使えない。webhook が不要な Ingress Controller を選ぶ必要がある。
3. **macOS host → VM IP の直接 TCP 到達は未確証**。`vmnet` が提供する L2 セグメントは
   pod-host プロセス内に閉じており、host の他プロセスから VM IP への直接到達が保証されない。
4. **名前解決の自動化はスコープ外**。kind と同様に、Ingress の FQDN を DNS で自動解決する機能(
   `/etc/hosts` 自動編集・nip.io・クラスタ DNS への自動登録)はこの時点では提供しない方針とした。
   理由: 常駐デーモンが `/etc/hosts` を書き換える副作用はユーザーが望まない場合が多く、
   nip.io への外部依存もオフライン開発環境で問題になる。代わりに利用者の手動 hosts 編集 / Host ヘッダ直指定 /
   EXTERNAL-IP 直叩きで対応できると判断した。

## Decision

### A1 — Ingress Controller を Pod として動かす (Traefik 採用)

**採用: Traefik** を `Deployment + Service(type=LoadBalancer)` でクラスタ内に配置する。

- ingress-nginx は admission webhook (`ValidatingWebhookConfiguration`) が必須のため制約 2 で使えない。
  Traefik は webhook を持たず、kubeapplet の現状でもそのままデプロイできる。
- `hostPort` / `hostNetwork` は使用しない。
  代わりに B1(VIP) と B2(host port-forward) の2経路で外部到達性を提供する。
- Traefik は `kubernetes.io/ingress.class` アノテーションまたは `IngressClass` リソースで識別する。
  Ingress ルーティングルール・TLS 終端は Traefik の標準機能に委ねる。

### B1 — LoadBalancer VIP を L2 ARP で実現

`type=LoadBalancer` の Service に対し、**podSubnet 内のアドレスを VIP として付与する**方式。

#### IP プラン (1クラスタ 1つの /24 内)

| 末尾オクテット | 用途 |
|---|---|
| `.1` | host bridge (vmnet) |
| `.2` | apiserver static pod |
| `.3` | etcd static pod |
| `.4` | CoreDNS static pod (ADR-0016) |
| `.5`〜`.5+N-1` | N ノードの gateway VM IP (ADR-0023 D-3: control-plane=.5, worker=.6, .7, …) |
| `.5+N`〜`.199` | Pod 動的 IP プール (ADR-0023 で従来の .6〜.199 から縮小) |
| `.200`〜`.250` | LoadBalancer VIP プール (51 個) |

VIP プールのデフォルト範囲(`.200`〜`.250`)は `ClusterDescriptor.loadBalancerVIPStart/End` で
per-cluster に設定可能。旧 cluster.json にフィールドがない場合はデフォルト値で補完(後方互換)。

#### VIP 採番: ServiceStatusReconciler (クラウドコントローラ相当)

`Sources/GatewayVM/ServiceStatusReconciler.swift` が担う。

- `ServiceInformer` のイベント(`added` / `modified` / `deleted`)を購読する。
- `type=LoadBalancer` かつ `status.loadBalancer.ingress` 未設定の Service を検出したら
  `VIPAllocator` から未使用 VIP を採番する。
- `GET /api/v1/namespaces/<ns>/services/<name>` で `resourceVersion` を取得し、
  `PATCH /api/v1/namespaces/<ns>/services/<name>/status`(`application/strategic-merge-patch+json`) で
  `status.loadBalancer.ingress[0].ip` に書き戻す。409 Conflict は最大 5 回リトライ(NodeController パターン)。
- Service 削除時は `VIPAllocator.release` で VIP をプールに戻す。
- VIP 集合が変化するたびに `onVIPsChanged` コールバックで呼び出し元に通知する。
  結線側(C1)は `GatewayVM.applyVirtualIPs` を渡し、control-plane gateway への ip addr add/del を連動させる。

#### VIP 採番器: VIPAllocator

`Sources/GatewayVM/VIPAllocator.swift`。`ServiceStatusReconciler` actor の内部に保持される struct で、
`Set<String>` ベースの O(1) 採番・解放を提供する。呼び出し元 actor が排他制御を保証する。

#### VIP の NIC 付与: GatewayVM.applyVirtualIPs

`Sources/GatewayVM/GatewayVM.swift` の `applyVirtualIPs(_ vips: [String])` が担う。

- **control-plane gateway (nodeIndex=0, `.5`) にのみ VIP を集約する**。
  複数 gateway が同一 IP を持つと L2 ARP 衝突が発生するため。
- 差分適用: `appliedVIPs` セットと新 VIP セットを比較し、削除分を先に `ip addr del <VIP>/32 dev eth0`、
  追加分を `ip addr add <VIP>/32 dev eth0` で適用する。同一セットなら no-op にスキップする。
- **nft DNAT は全 gateway に fan-out** する(既存の `ProxyReconciler` / ADR-0023 D-5 の仕組みを流用)。
  `ProxyReconciler.buildNftRuleset` が `status.loadBalancer.ingress[].ip` を VIP として読み取り、
  `ip daddr <VIP> <proto> dport <svcPort> ct state new dnat to <ep>:<targetPort>` を
  LoadBalancer Service の各ポートに対して生成する。VIP が未設定の場合はスキップし、
  次回の reconcile で VIP が設定された後に乗せる。

### B2 — host port-forward (kind の extraPortMappings 相当)

`cluster.yaml` の `nodes[].extraPortMappings` で host 側ポートと NodePort を対応させる機能。
**B1 の host→VIP 直接到達が未確証であることへの安全網**として位置付ける。

#### cluster.yaml 書式

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30080   # NodePort 番号
        hostPort: 8080         # macOS host 側のポート
        protocol: TCP          # デフォルト: TCP (UDP/SCTP は非対応)
        listenAddress: 127.0.0.1   # デフォルト: 127.0.0.1
  - role: worker
```

`containerPort` は ServicePort の `nodePort` 番号と解釈される。
`listenAddress` のデフォルトは `127.0.0.1` (非特権かつ他ホストから隔離)。
ユーザーが `0.0.0.0` を指定すれば全インターフェースで listen できる。

`ExtraPortMapping` は `Sources/ClusterManager/ExtraPortMapping.swift` で定義。
`NodeDescriptor.extraPortMappings` として `ClusterDescriptor` に永続化される(旧 cluster.json は空配列で後方互換)。

#### HostPortProxy

`Sources/kanata/Proxy/HostPortProxy.swift` が実装する。`APIServerProxy` と同一の exec-based relay パターン。

per-connection の動作:

1. `hostPort` で listen しているソケットに接続を受け付ける。
2. `containerPort`(= NodePort 番号)に一致する `nodePort` を持つ Service を
   `serviceClient.listServices()` でオンデマンドに検索する。
3. その Service に対応する `EndpointSlice` を `endpointSliceClient.listEndpointSlices()` で取得し、
   Ready な IPv4 endpoint アドレスを収集する。
4. `findPodUID(byPodIP:)` で pod IP → pod UID を解決する。
5. `findContainerName(byPodIP:)` で pod IP → 最初のアプリコンテナ名を解決する。
6. `execRunner.startExec(podUID:params:)` で
   `/run/kanata/bin/kanata-probe portforward --host 127.0.0.1 --port <targetPort>` を exec し、
   `relayViaExec` で双方向中継する。

exec tunnel は VM 内の loopback (`127.0.0.1:targetPort`) に接続するため、
**host → VM IP の直接 TCP 到達性に一切依存しない**。
APIServerProxy と同一の `DispatchSource` ベースノンブロッキング I/O + `withTaskGroup` による双方向 relay を使用する。

UDP / SCTP は exec-based tunnel では非対応のためスキップする。
endpoint 解決はオンデマンド list のため接続ごとにレイテンシが発生する
(常駐 informer との結合を避けてシンプルさを優先した)。

### 名前解決はスコープ外

Ingress の FQDN を自動的に解決する仕組みは提供しない。Context §4 の理由による。

利用者は以下のいずれかで対応する:

| 方法 | 例 |
|---|---|
| `curl -H 'Host: example.com' http://<EXTERNAL-IP>/` | Host ヘッダ直指定 |
| `/etc/hosts` に手動追記 | `192.168.210.200 example.com` |
| `extraPortMappings` + localhost アクセス | `http://127.0.0.1:8080/` (B2 経由) |

## 実装コンポーネント対応表

| コンポーネント | ファイル | 担当 |
|---|---|---|
| VIP 採番器 | `Sources/GatewayVM/VIPAllocator.swift` | B1 VIPAllocator |
| クラウドコントローラ相当(VIP 採番・書き戻し) | `Sources/GatewayVM/ServiceStatusReconciler.swift` | B1 ServiceStatusReconciler |
| gateway NIC への VIP 付与 (ip addr add/del) | `Sources/GatewayVM/GatewayVM.swift` `applyVirtualIPs` | B1 VIP-NIC |
| nft DNAT ルール生成 (VIP 含む) | `Sources/GatewayVM/ProxyReconciler.swift` | 既存 ProxyReconciler に拡張 |
| host port-forward proxy | `Sources/kanata/Proxy/HostPortProxy.swift` | B2 HostPortProxy |
| extraPortMappings 型定義 | `Sources/ClusterManager/ExtraPortMapping.swift` | ExtraPortMapping |
| cluster.yaml パーサ(extraPortMappings 拡張) | `Sources/ClusterManager/ClusterConfig.swift` | ClusterConfigParser |
| ノードメタデータ永続化(extraPortMappings 追加) | `Sources/ClusterManager/ClusterDescriptor.swift` | NodeDescriptor |
| VIP プール導出ヘルパ | `Sources/ClusterManager/ClusterPaths.swift` | ClusterPaths |
| クラスタ作成 CLI | `Sources/kanata/Commands/CreateCluster.swift` | create cluster --config |

## Consequences

### 正

- Traefik を使うことで webhook 未実装の制約を回避しつつ、標準的な Kubernetes Ingress リソースをそのまま使える。
- B2 (host port-forward) により host → VM IP 直接到達が未確証でも確実な通信経路を確保できる。
- kind の `extraPortMappings` と同一書式を採用したため、既存の kind config をほぼそのまま流用できる。
- VIP 採番と nft DNAT 生成を分離したため、ADR-0023 D-5 の fan-out 機構(全 gateway に同一ルールセット)をそのまま使い続けられる。

### 負

- **host → VIP 直接到達(B1 単独の外部到達)は未検証**。vmnet の L2 セグメント外から `.200`〜`.250` 帯への
  疎通が実機で成立するかは未確認。B2 の exec relay が確実な代替路。
- **VIP は control-plane gateway 集約のため SPOF** になる。control-plane gateway 停止時に全 VIP が落ちる。
  複数 gateway 間の VIP 分散(BGP / VRRP 等)はスコープ外。
- `HostPortProxy` の endpoint 解決はオンデマンド list。接続ごとに Kubernetes API への list が発生し、
  高頻度接続ではレイテンシが問題になりうる。将来は常駐 informer キャッシュへの切替を検討する。
- `ServiceStatusReconciler.reconcileDeleted` は `async` でないため `Task { await callback?(vips) }` で
  非同期発火する。`applyVirtualIPs` は actor 冪等なので安全だが、削除直後の gateway VIP 反映に
  1 イベントループ遅れが生じる可能性がある。
- UDP / SCTP の `extraPortMappings` は B2 で非対応(exec-based tunnel が TCP のみ)。UDP が必要な場合は
  将来の別方式(UDP port-forward)が必要。

### 未解決リスク

- Traefik Deployment がスケジュールされるノードの `extraPortMappings` にのみマッピングが有効になる。
  マルチノード構成で Traefik が worker ノードにスケジュールされ、かつ worker ノードの
  `extraPortMappings` を設定していない場合、B2 経路が通らない(利用者が設定する必要がある)。
- VIP プール (.200〜.250) と Pod IP プール (.5+N〜.199) の境界は `ClusterDescriptor.loadBalancerVIPStart`
  で制御するが、ノード数が増えると gateway IP (.5+N-1) と Pod IP プール下端が近接する。
  ノード数上限(IP プランの観点から ~10〜20 ノード)を超えるクラスタでは
  `loadBalancerVIPStart` を手動調整するか、IP プランを見直す必要がある。

## Alternatives (却下)

### ingress-nginx

`ValidatingWebhookConfiguration` が必須で、kubeapplet で webhook CA 検証が未実装のため使えない。却下。

### hostNetwork / hostPort でコンテナを直接 listen させる

`hostNetwork: true` または `hostPort` を使えば B2 なしで host 側ポートを直接 listen できる。
しかし「Pod が host の network namespace を共有する」機能は kubeapplet が対応していない。
将来の実装候補ではあるが現時点では却下。

### macOS host から VM IP への直接到達を確保する方式

`vmnet` + `NATNetworkInterface` の構成で host から VM の `.200`〜`.250` 帯に到達できれば B1 のみで
外部到達性が確立する。macOS の vmnet が host ← → guest の L3 ルーティングをどう扱うかは未確認。
B1 を補完する安全網として B2 を用意し、host 到達性の確認を将来タスクに委ねた。
