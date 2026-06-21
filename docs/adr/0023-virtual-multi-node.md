# ADR-0023 — 仮想マルチノード (1クラスタ内の複数論理ノード, kind 互換 YAML)

- Status: Accepted (2026-06-21 実装完了・build 緑・単体テスト緑 / 実機 e2e ゲートは保留)
- Date: 2026-06-20
- Deciders: mazrean
- 関連: ADR-0021 (multi-cluster), ADR-0022 (vmnet pod-host 集約), ADR-0011 (gateway netns)

## Context

ADR-0021 で「1クラスタ=1独立プロセス・**1クラスタ1ノード(v1)**」まで実装し、
マルチノードは「将来を妨げない設計」で保留した。ADR-0022 で「1クラスタ=1 pod-host プロセスが
vmnet network を1つ所有し、全 pod の VM をそこに集約」した。

目標: **1クラスタの中に複数の仮想ノードを立て、kind と同様に YAML で宣言できる**ようにする。

```yaml
# cluster.yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane    # 暗黙ホストCP (省略可)
  - role: worker
  - role: worker
```

```
kanata create cluster dev --config cluster.yaml
kubectl --context kanata-dev get nodes
# NAME            STATUS   ROLES           AGE
# <host>          Ready    control-plane   1m
# dev-worker      Ready    <none>          1m
# dev-worker2     Ready    <none>          1m
```

### 制約が設計を一意に絞る (vmnet)

`VZVmnetNetworkDeviceAttachment` の「network は**作成プロセス**しか使えない」制約 (ADR-0022) と
予約上限32により:

- **pod 間の L2 をノードを跨いで共有するには、同一プロセス・同一 vmnet network が必須。**
- ゆえに仮想ノードを **別プロセスにはできない**。別プロセス化は (a) pod 間ノード跨ぎ通信を壊し、
  (b) ノードごとに vmnet 予約を食って ADR-0022 の成果を無に帰す。**却下。**

→ **仮想ノードは「1プロセス内の論理 identity」として実装する。** 物理基盤(vmnet・VM ホスティング)は
1クラスタで共有し、その上に N 個のノードスタックを載せる。

### 土台はすでに揃っている

- `Node.status.daemonEndpoints.kubeletEndpoint.Port` を NodeController が既に広告している
  (`NodeController.swift:358`)。**ノードごとに別ポート**を広告すれば、同一ホスト IP でも
  apiserver は各 kubelet を区別・到達できる。
- ADR-0022 で1つの `vmnet_network_ref` に N 個の VM をぶら下げる構造が実装済み
  (`PodRuntimeImpl` が network 所有、`NATNetworkInterface(reference:)` 共有)。
- `ClusterPaths` がパス導出の単一ソース、`ClusterDescriptor`/`ClusterRegistry` が永続化の単一ソース。

## Decision

### D-1. トポロジ: 暗黙ホストCP + N worker

- **ホストノード** は常に存在する(今日の挙動)。CP static pod
  (apiserver/etcd/cm/scheduler/coredns) をホストし、`role: control-plane` の Node として登録する。
  v1 では schedulable のまま(今日通り)。
- YAML の `nodes:` に列挙された `role: worker` 1件につき、**worker 仮想ノードを1つ追加**する。
  worker は CP static pod を持たず、スケジュールされた user pod と自ノードの GatewayVM だけを動かす。
- `role: control-plane` エントリは**高々1つ**まで受理し、それは常にホストノードに写像する(暗黙)。
  v1 では multi-CP(HA)は対象外。
- `--config` 省略時は **1ノード(ホストのみ)** = 完全に今日の挙動。後方互換。

### D-2. YAML スキーマ: kind 互換 (最小サブセット)

受理するキー(v1):

| キー | 値 | v1 の扱い |
|---|---|---|
| `kind` | `Cluster` | 検証のみ(不一致はエラー) |
| `apiVersion` | `kind.x-k8s.io/v1alpha4` | 検証のみ(緩く許容) |
| `name` | string | あれば `create cluster <name>` の引数より優先しない(引数を正とする。v1 は無視 or 一致検証) |
| `nodes[].role` | `control-plane` \| `worker` | 必須。v1 はこの2値のみ |

**v1 で無視するフィールド**(将来拡張、パースエラーにはしない):
`nodes[].labels`, `nodes[].kubeadmConfigPatches`, `nodes[].extraMounts`, `nodes[].extraPortMappings`,
`networking.*` 等。未知キーは**警告ログを出して無視**(kind 設定をそのまま貼れる体験を優先)。

ノード名は YAML では受け取らない(v1)。kind 流に自動命名する(D-3)。

### D-3. ノード命名・ポート・IP の割当規則

- **ノード名**:
  - control-plane(ホスト) = 今日通り `--node-name`(デフォルト hostname)。
  - worker = kind 流に `<cluster>-worker`, `<cluster>-worker2`, `<cluster>-worker3`, …
- **kubelet ポート**: クラスタの base port(`ClusterDescriptor.kubeletPort`)を control-plane に、
  worker は base+1, base+2, … を**ノードごとに**割り当てる。全ノードが同一ホスト上で別ポートを listen。
  各ノードの `daemonEndpoints.kubeletEndpoint.Port` で広告。
  - ポート枯渇回避: 1クラスタが消費するポート帯を `[base, base+nodeCount)` とし、
    `KubeletPortAllocator` のクラスタ間割当をこの帯単位に変更する(後述 F-2)。
- **IP プラン**(1つの /24・1つの network 内):
  - `.1` host bridge / `.2` apiserver / `.3` etcd / `.4` coredns(不変)。
  - `.5` から **ノードごとに gateway IP を1つ**: host gw=`.5`, worker gw=`.6`, `.7`, …
  - pod プールは `.(5+nodeCount) 〜 .254` の**共有プール**。L2 は1つなので分割不要。
    pod がどのノードに属すかは論理(scheduling)で決まり、IP レンジでは分けない。
  - 各 pod の **default route / DNS は自ノードの gateway IP** に向ける(D-5)。

### D-4. コンポーネントモデル: 共有基盤 + per-node スタック

run-node プロセスを「**クラスタ共有サービス**」と「**per-node サービス**」に分離する。

```
run-node プロセス (1クラスタ)
├─ 【共有】VmnetNetworkOwner            … network 1つ所有 (予約1)
├─ 【共有】PodRuntimeImpl (VM 基盤)     … 全ノードの pod/gateway VM を抱える共有 IP プール
├─ 【共有】APIServerProxy               … 127.0.0.1:6443 → apiserver
├─ 【共有】ControlPlaneStaticPods + StaticPodSource … CP manifest (ホストノードのみ)
├─ 【共有】PKI / CSR / kubeconfig
│
├─ 【node: host(control-plane)】 NodeController + PodController + KubeletServer(:base) + GatewayVM(.5)
├─ 【node: worker1】              NodeController + PodController + KubeletServer(:base+1) + GatewayVM(.6)
└─ 【node: worker2】              NodeController + PodController + KubeletServer(:base+2) + GatewayVM(.7)
```

- **PodRuntimeImpl は1つ**(共有 VM 基盤)。vmnet・IP プール・VM ライフサイクルを一手に持つ。
  「gateway は固定 UID `kanata-gateway` 1つ」という前提を撤廃し、**任意個の gateway UID
  (`kanata-gateway-<node>`)** を扱えるよう一般化する(`gatewaySocketPath()` / `runningShims`)。
- **NodeController / PodController / KubeletServer / GatewayVM は per-node に N インスタンス**。
  各々が自ノードの nodeName / kubeletPort / gateway IP / coreDNS スコープを持つ。
- **Logger label** に node 識別子を付与し、N インスタンスのログが混ざらないようにする。

### D-5. Gateway: ノードごとに1つ (ユーザ要件「複数の GatewayVM で1クラスタ」)

- 各仮想ノードは GatewayVM を1つ持つ。UID=`kanata-gateway-<node>`、IP=D-3 の割当、
  socket=`<runDir>/<uid>.sock`(UID 由来で自動分離)。VM netns に自分の nft を適用。
- **pod → gateway 紐付け(N-0 で実証・凍結 2026-06-21)**:
  `NATNetworkInterface.ipv4Gateway` がゲスト VM の default route の向き先である
  (containerization `routeAddDefault`)。現状 `PodShimService.bootVM` は
  これを `subnetBase.1`(vmnet host bridge)にハードコードしているため、pod の ClusterIP/DNS 宛
  トラフィックは gateway VM(`.5`)の nft prerouting を**素通りする**。
  → **修正設計**: 各 pod の `ipv4Gateway` を**自ノードの gateway VM IP**(`.5`/`.6`/`.7`)に設定する。
  これにより pod のデフォルトルートが gateway VM を向き、ClusterIP は prerouting DNAT、
  それ以外は ip_forward + masquerade で `.1` → macOS vmnet NAT → internet に抜ける。
  gateway VM **自身**の `ipv4Gateway` は `.1` のまま(自分を向いてループさせない)。
  `pod.uid == gatewayUID` で判別し、gateway VM 起動時は `owner.actualGateway`(`.1`)、
  通常 pod 起動時は `nodeContext.gatewayIP` を `VmnetSource.injected.gateway:` に渡す。
  **resolv.conf は変更しない**(nameserver は clusterDNS `10.96.0.10` のまま。DNS も上記ルートで
  gateway VM に届き DNAT される)。
  - ノード文脈の型(凍結): `struct NodeNetworkContext { let gatewayIP: String; let gatewayUID: String }`。
    `PodController-i` が `startPod(pod:nodeContext:)` で渡す(N-4 が受け口、N-7 が渡し手、N-10 が bootVM 反映)。
  - **重要な含意**: この変更で gateway VM が pod ネットワーク egress の**必須経路**になる
    (現状は gateway 不在でも pod は `.1` 経由で internet 可)。これは挙動変化であり、
    かつ**単一ノードの ClusterIP 経路の潜在バグ修正**でもある(nodes=1 でも host gateway `.5` を向くよう直る)。
    詳細分析: `docs/design/multi-node-pod-gateway-routing.md`。
- **Service/DNS 制御面**: v1 は**クラスタ単位の単一 `ServiceProxyController`** が Service/EndpointSlice を
  1セットの informer で watch し、生成した nft ルールセットを **N 個の gateway に fan-out** する。
  CoreDNS は CP static pod 1つ(`.4`)のまま。`DnsZoneReconciler` の cluster.hosts 書き出しは
  クラスタ単位で1回。(per-node 独立 kube-proxy 化は将来。v1 は watch 負荷を抑える fan-out 案。)

### D-6. launchd / プロセス境界は不変

- **1クラスタ = 1 launchd ジョブ = 1 run-node プロセス**(ADR-0021/0022 のまま)。
  マルチノードはプロセスを増やさない。plist は1つ。`LaunchdManager` の plist 生成は基本不変。
- worker 数・ノード設定は `ClusterDescriptor`(cluster.json)に持たせ、run-node 起動時に読む。
  plist の ProgramArguments は変えない(ADR-0021 §D-1 の方針踏襲: per-cluster 値は descriptor 経由)。

### D-7. ClusterDescriptor 拡張

`ClusterDescriptor` に **ノード配列**を追加する。後方互換のため Codable をデフォルト付きで拡張。

```swift
public struct NodeDescriptor: Codable, Sendable {
    public var name: String        // "<host>" or "<cluster>-worker"...
    public var role: NodeRole      // .controlPlane | .worker
    public var kubeletPort: Int    // base, base+1, ...
    public var gatewayIP: String   // ".5", ".6", ... (フル IP)
}
public enum NodeRole: String, Codable, Sendable { case controlPlane, worker }

// ClusterDescriptor に追加 (省略時は [host control-plane 1件] とみなす後方互換デコード)
public var nodes: [NodeDescriptor]
```

## 作業分解 (Work Breakdown)

依存順。**ホットスポットファイルは単独オーナー必須**(ADR-0021 §F の規律を踏襲)。

### Phase 0 — 基盤 + 設計確定 (critical path / 少人数・直列寄り)

| ID | 作業 | ファイル(オーナー単独) | 依存 |
|---|---|---|---|
| **N-0** | ADR 確定 + pod→gateway ルーティング詳細設計(netns/route/resolv.conf の具体)を本 ADR に追記。インタフェース契約(下記の型シグネチャ)を凍結 | このADR | — |
| **N-1** | `ClusterConfig`: kind 互換 YAML パーサ(`kind: Cluster`/`nodes[].role`、未知キー警告無視)。`NodeDescriptor`/`NodeRole`。`ClusterDescriptor.nodes` 拡張 + 後方互換デコード | `Sources/ClusterManager/ClusterConfig.swift`(新), `ClusterDescriptor.swift` | N-0 |
| **N-2** | `ClusterPaths` の per-node 導出(必要なら) + `KubeletPortAllocator` をクラスタ帯`[base,base+count)`割当に拡張 + ノード名/IP/ポート算出ヘルパ | `ClusterPaths.swift`, `SubnetAllocator.swift` | N-0 |
| **N-3** | **run-node リファクタの骨格**: 共有サービス生成と per-node スタック生成を分離する構造を `KanataCommand.swift` に導入(per-node スタックを配列で起動する TaskGroup 化)。中身は後続が埋める足場 | `Sources/kanata/KanataCommand.swift`(単独) | N-0,N-1,N-2 |

### Phase 1 — per-node 実装 (N-1〜N-3 完了後・並列)

| ID | 作業 | ファイル | 依存 |
|---|---|---|---|
| **N-4** | `PodRuntimeImpl` の gateway 一般化: 固定 `gatewayUID` を撤廃し任意個の gateway UID を扱う。`gatewaySocketPath(uid:)` 化。startPod に **ノード文脈(gateway IP)** を受け渡す引数追加。IP プールの gateway 予約をノード数ぶんに | `Sources/PodRuntime/PodRuntimeImpl.swift`(単独) | N-3 |
| **N-5** | `GatewayVM` の per-node 化: UID=`kanata-gateway-<node>`、gateway IP/socket/coreDNS スコープを引数化。N インスタンス起動可能に | `Sources/GatewayVM/GatewayVM.swift`(単独) | N-4 |
| **N-6** | `ServiceProxyController` を **fan-out** 化: 単一 informer → N gateway への nft 適用。DNS zone は1回 | `Sources/GatewayVM/ServiceProxyController.swift`, `ProxyReconciler.swift`(単独) | N-5 |
| **N-7** | `PodController` の per-node 化: nodeName ごとのインフォーマ・ワークキュー。startPod 時に自ノード gateway 文脈を渡す。Logger label に node | `Sources/PodController/`(単独) | N-3,N-4 |
| **N-8** | `NodeController` の per-node 化: N ノードの登録/Lease/Status。kubeletPort/gatewayIP/labels(role)をノードごとに。control-plane role ラベル付与 | `Sources/NodeController/`(単独) | N-3 |
| **N-9** | `KubeletServer` の N インスタンス化(ポート別 listen)。serving cert SAN に各ノード kubelet ポート/名を反映 | `Sources/KubeletServer/`, `Sources/kanata/KanataCommand.swift` 連携 | N-3 |
| **N-10** | pod→gateway ルーティング実装(N-0 の設計どおり): resolv.conf / default route をノード gateway に向ける | `PodRuntime`/`PodHost`(N-4 と調整) | N-0,N-4 |
| **N-11** | CLI: `create cluster --config <yaml>`。YAML→`ClusterDescriptor.nodes` 確定→ノード名/ポート/IP 割当→permanent 化。`get nodes`/`get clusters` 表示にノード数 | `Sources/kanata/Commands/CreateCluster.swift` ほか(単独) | N-1,N-2 |
| **N-12** | PKI/kubeconfig: kubelet serving 証明書の SAN に全ノードの (name, host IP) を含める。CP 不変 | `Sources/ControlPlane/`(単独) | N-1 |

### Phase 2 — テスト / e2e / docs / 統合 (Phase 1 後)

| ID | 作業 | 依存 |
|---|---|---|
| **N-13** | `ClusterConfig`/`KubeletPortAllocator`/`ClusterDescriptor` の単体テスト | N-1,N-2 |
| **N-14** | per-node コンポーネント(GatewayVM 複数, PodController 複数)の単体テスト | N-5,N-7 |
| **N-15** | e2e: `create cluster --config 3node.yaml` → 3 Node Ready → ノード跨ぎ pod 通信 → 各 worker に pod スケジュール | N-11 |
| **N-16** | docs: architecture.md / modules.md / user/configuration.md にマルチノード追記。本 ADR を Accepted に | 全 |
| **N-17** | 統合・build 緑化・全テスト緑・レビュー指摘の収束 | 全 |

### ホットスポット(単独オーナー厳守)

`KanataCommand.swift`(N-3), `PodRuntimeImpl.swift`(N-4), `GatewayVM.swift`(N-5),
`Package.swift`(N-1 オーナーが集約), `CreateCluster.swift`(N-11), `ClusterDescriptor.swift`(N-1)。

## Consequences

### 正
- 1ホスト・1プロセス・1 vmnet 予約のまま、`kubectl get nodes` に複数ノードが見える kind 風 dev 体験。
- pod 間ノード跨ぎ通信が L2 共有で自然に成立(ルーティング不要)。
- ADR-0022 の予約モデルを温存(マルチノードはプロセスも予約も増やさない)。

### 負
- run-node の構造が「1ノード暗黙」から「共有基盤 + per-node 配列」へ。リファクタ範囲が広い。
- per-node GatewayVM ぶん microVM が増える(ノード数に比例してメモリ消費)。
- ノードは同一物理ホスト・同一 InternalIP を共有するため、本物のノード障害分離は再現しない(dev 用途と割り切る)。
- 単一 `ServiceProxyController` fan-out は per-node 独立 kube-proxy とは異なる(v1 割り切り)。

### 検証ゲート (Done)
1. `create cluster --config 3node.yaml` で control-plane + worker×2 の3 Node が Ready。
2. 各 worker に nodeSelector で pod をスケジュール→ Running、`kubectl logs/exec` がノード別ポートで通る。
3. ノード跨ぎ pod-to-pod 通信 PASS、ClusterIP Service が各ノードの pod から解決・到達。
4. `--config` 省略時は1ノードで従来 e2e 緑(後方互換)。vmnet 予約は1(枯渇なし)。
5. 既存 M12〜M23 e2e 緑。
6. **pod egress 回帰**(D-5 の挙動変化由来): pod の internet egress が単一/マルチ両方で通る
   (default route が gateway VM 経由に変わったため。gateway VM の ip_forward+masquerade で `.1` へ抜けること)。
   gateway VM 未起動時に pod ネットワークが落ちる degradation を docs に明記。

### 実装ステータス (2026-06-21)

**達成済み**:
- 全作業項目 N-0〜N-17 実装完了。`swift build` 緑、`swift test` 単体スイート緑
  (`ControlPlaneReadiness` / `PodControllerPerNodeTests` は並列負荷下の fixed-sleep timing flaky。
  単独実行で PASS、共有状態起因ではなく退行でないことをレビューで確認)。
- 構造ゲート机上確認: gatewayUID 単一ソース / per-node N インスタンス生成 / Logger 分離 /
  単一 ServiceProxyController fan-out / control-plane role ラベル。
- e2e スクリプト整備済み(`e2e/e2e-multinode.sh` T0-T6 + `e2e/manifests/3node-cluster.yaml`)。

**保留(実機が必要)**:
- 上記ゲート 1〜3・6 の**実機 e2e 実走**(3 Node Ready / worker スケジュール / ノード跨ぎ通信 /
  ClusterIP / egress)。スクリプトは準備済み、`make e2e-multinode`(`KANATA_E2E_HARDWARE=1`)で実走可能。
- D-5 の routing 変更(pod の default route を gateway VM へ)が実機で ClusterIP/DNS/egress を
  実際に通すことの確認。単一ノードの潜在バグ修正効果の実機確証も含む。

## Alternatives(却下)
- **別プロセス/別 network per node**: pod 間ノード跨ぎ通信を壊し vmnet 予約を食う。ADR-0022 に逆行。却下。
- **per-node 独立 kube-proxy(各ノードが自前で watch)**: 忠実だが watch 負荷 N 倍。v1 は単一 fan-out。将来再検討。
</content>
</invoke>
