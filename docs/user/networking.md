# ネットワーク

kanata のネットワークモデルと、ユーザーが意識すべき挙動・制約を説明する。

---

## self-host モードにおける kubectl 接続先

self-host モード（デフォルト）では kube-apiserver は vmnet サブネット上の固定 IP で動作する。

| 項目 | 値（本番 pod-subnet `192.168.210.0` の場合） |
|---|---|
| kube-apiserver IP | `192.168.210.2` |
| kube-apiserver ポート | `6443` |
| apiserver URL | `https://192.168.210.2:6443` |

この URL は kanata 初回起動時に `~/.kanata/admin.kubeconfig` へ書き込まれ、
`~/.kube/config` の context `kanata` からも参照される。

`kubectl --context kanata` は macOS ホスト上のローカルアドレスへ直接接続する。
外部ネットワークを経由しないため、インターネット接続は不要。

---

## 全体像

```text
                         macOS ホスト (Apple Silicon)
  ┌──────────────────────────────────────────────────────────────────┐
  │                                                                  │
  │  vmnet (仮想 L2 ブリッジ)  192.168.x.0/24                       │
  │  ┌─────────────────────────────────────────────────────────────┐ │
  │  │                                                             │ │
  │  │  GatewayVM (.1)          Pod VM (.5〜)    CoreDNS VM (.4)  │ │
  │  │  ┌─────────────┐         ┌──────────┐    ┌──────────────┐  │ │
  │  │  │ kube-proxy  │  DNAT   │  Pod A   │    │  CoreDNS     │  │ │
  │  │  │ (nftables)  │◀────────│          │    │  :53         │  │ │
  │  │  │             │         └──────────┘    └──────────────┘  │ │
  │  │  │ masquerade  │         ┌──────────┐          ▲           │ │
  │  │  └─────────────┘         │  Pod B   │          │           │ │
  │  │         │                └──────────┘    kube-dns DNAT     │ │
  │  │         │  ClusterIP→PodIP                (10.96.0.10 →    │ │
  │  │         └─────────────────────────────────.4:53)          │ │
  │  └─────────────────────────────────────────────────────────────┘ │
  │                        ▲                                         │
  │               (外部クラスタとの通信は kubectl/kubeconfig 経由)    │
  └──────────────────────────────────────────────────────────────────┘
```

各 Pod VM はゲートウェイ VM (`.1`) をデフォルトルートとして持ち、
クラスタ内通信はすべて vmnet ブリッジを通る。

---

## Pod IP

各 Pod には macOS ローカルの vmnet サブネット内の IP が割り当てられる。

- Pod IP は `.2`〜`.254` の範囲から先頭の空きを順に採番する。
- `.1` はゲートウェイ VM、`.2`/`.3`/`.4` は CP static pod (kube-apiserver/etcd/CoreDNS) 用に予約済みのため、一般 Pod は実質 `.5` 以降に払い出される。
- サブネット全体が macOS の vmnet ブリッジ上に存在する。

**制約**: Pod IP は macOS ホストの外部からは直接到達できない。
同一 Mac 上の Pod 同士は通信できるが、別のノード (Linux ノードなど) の Pod から
kanata Pod IP への直接ルーティングは動作しない。

クラスタ内の他ノードから kanata Pod へアクセスするには Service (ClusterIP または NodePort) を使う。

---

## Service (ClusterIP)

ClusterIP Service には Kubernetes が `10.96.0.0/16` 内の仮想 IP を割り当てる。
kanata はゲートウェイ VM 上の nftables で ClusterIP への通信を実 Pod IP へ DNAT し、
masquerade で返りパケットを正しく戻す。

### 仕組み

1. Pod VM から `ClusterIP:port` へパケットを送ると、デフォルトルート経由でゲートウェイ VM (.1) に届く。
2. ゲートウェイ VM の nftables が DNAT ルールで実 Pod IP へ転送する。
3. 実 Pod (同じ vmnet 内) がレスポンスを返し、masquerade で Pod VM に戻る。

```text
Pod VM → GatewayVM(DNAT) → 実 Pod VM → GatewayVM(masquerade) → Pod VM
```

ロードバランシングは round-robin (`numgen inc mod N`)。Ready 状態の endpoint のみ対象。

### 現時点の対応 Service type

| type | 状態 |
|---|---|
| ClusterIP | 対応 |
| NodePort | 対応(後述) |
| LoadBalancer | 未対応(将来の ADR で検討) |
| ExternalName | 未対応 |
| headless Service | 未対応(将来対応予定) |

---

## クラスタ DNS

kanata は CoreDNS を CP static pod として起動し、`<svc>.<ns>.svc.cluster.local` 形式の
A レコード解決を提供する。

### CoreDNS の配置

CoreDNS は独立した軽量 Linux VM として動き、固定 IP `podSubnet.4` を持つ
(例: `192.168.x.4`)。GatewayVM とは別プロセスのため、DNS 障害がゲートウェイ VM に
波及しない。

### DNS クエリの経路

Pod VM 内の `/etc/resolv.conf` には `nameserver 10.96.0.10`(kube-dns ClusterIP)が設定される。

```text
Pod VM
  └─ DNS クエリ → 10.96.0.10:53
       └─ GatewayVM の nftables DNAT → CoreDNS VM (podSubnet.4):53
            └─ cluster.hosts から A レコードを返す
```

GatewayVM が `10.96.0.10 → podSubnet.4:53` へ固定 DNAT するため、
Pod は kube-dns の ClusterIP を変えずに DNS を利用できる。

### 解決できる名前

- `<service>.<namespace>.svc.cluster.local`
- `<service>.<namespace>` (ndots:5 のサーチドメイン展開)

外部ホスト名 (`google.com` など) は解決できない。CoreDNS はクラスタ DNS 専用で、
外部フォワーディングを行わない(ゲートウェイ VM がインターネットに到達できないため)。

### DNS の起動タイミング

kanata 起動シーケンス中は CoreDNS VM が Ready になるまでの間、DNS が一時的に利用できない。
通常 Pod は timeout/retry で自動回復する。CP Pod (`dnsPolicy: None`) には影響しない。

---

## NodePort

NodePort Service を作成すると、kanata ホスト (macOS) のポートでアクセスできる。

- GatewayVM の nftables が NodePort のトラフィックを実 Pod IP へ転送する。
- macOS ホストから `localhost:<nodePort>` でアクセス可能。

詳細な実装は将来の milestone で拡充予定。

---

## スコープ外・未対応

| 機能 | 状態 |
|---|---|
| NetworkPolicy | 非対応。指定時は Pod Failed + Event を記録 |
| 他ノードから Pod IP への直接到達 | 非対応(Pod IP は macOS ローカルの vmnet 内のみ) |
| hostNetwork | 非対応(指定時は Pod Failed + Event を記録) |
| sessionAffinity | 未対応(将来 nft `ct` モジュールで対応予定) |
| SRV / PTR レコード | 未対応 |
| Topology Aware Routing | 未対応(全 endpoint を均等分散) |
| headless Service | 未対応 |
| 外部名前解決 (クラスタ外 DNS) | 非対応(CoreDNS に外部フォワーディングなし) |

---

## 補足: IP アドレス割り当てまとめ

| 用途 | IP | 備考 |
|---|---|---|
| GatewayVM | `podSubnet.1` | nftables / kube-proxy |
| kube-apiserver (CP) | `podSubnet.2` | CP static pod |
| etcd (CP) | `podSubnet.3` | CP static pod |
| CoreDNS (CP) | `podSubnet.4` | CP static pod |
| 通常 Pod (動的割当) | `podSubnet.5`〜`.254` | `.1`〜`.4` を除く先頭空きから順に払い出し |
| kube-dns ClusterIP | `10.96.0.10` | GatewayVM が DNAT で CoreDNS へ転送 |
| ClusterIP 範囲 | `10.96.0.0/16` | Kubernetes 標準 |

---

## 関連リソース

- ネットワーク設計の詳細 → `../dev/architecture.md`(dev-D 担当)
- ゲートウェイ VM 選定の経緯 → `../adr/0005-gateway-vm-networking.md`
- netns 方式と GatewayControl プロトコル → `../adr/0011-gateway-vm-netns-and-control-protocol.md`
- CoreDNS static pod 移設 → `../adr/0016-coredns-static-pod.md`
