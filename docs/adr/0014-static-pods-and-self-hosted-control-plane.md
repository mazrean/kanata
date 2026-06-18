# ADR-0014 — static pod 機構とセルフホスト型コントロールプレーン

- Status: Draft
- Date: 2026-06-16
- Deciders: mazrean

## Context

M13 では 2 つのゴールを同時に達成する:

1. **static pod 機構**: manifest ディレクトリを監視し、apiserver を介さず `PodRuntime` に直接 Pod を流す。
   apiserver が到達可能になったら mirror pod を best-effort で生成する。
2. **セルフホスト型 CP**: etcd / kube-apiserver / kube-controller-manager / kube-scheduler を
   kanata 上の static pod として起動し、kind に頼わずコントロールプレーンを構築する。
   最小受け入れ基準: `kubectl get nodes` が通ること。

### 制約の整理

- **hostNetwork はスコープ外**: README §スコープ外 に明記されており、現在 `validatePodSpec` が
  `hostNetwork: true` を検出すると Pod Failed にする
  (`Sources/PodController/PodController.swift:794`)。
- **CP コンポーネントは hostNetwork を要求する**: etcd / apiserver はデフォルトで
  ホスト IP / ループバックをリッスンし、kanata 自身が apiserver に到達する必要がある。
- **vmnet サブネット**: 各 Pod VM は `podSubnet`(例 `192.168.200.0/24`)内の IP を得る。
  kanata(ホスト Mac)は vmnet ブリッジのゲートウェイ側にいるため、
  Pod VM の IP には到達できる(`GatewayVM` の DNAT と独立)。

---

## CP ネットワーク方式の比較

### 案 A: static pod 限定の hostNetwork 例外パス

static pod に限り `hostNetwork: true` を許可し、apiserver を Mac 側の `127.0.0.1:6443`
(またはプライマリ IP:6443) でリッスンさせ、kanata の kubeconfig をそこへ向ける。

#### 実現可能性

`validatePodSpec`(`PodController.swift:790`) の `hostNetwork` チェックに static pod 由来の
フラグを渡して迂回させる必要がある。現在の呼び出しパスは:

```
PodController.reconcilePod → validatePodSpec(pod)
```

static pod のメタデータにアノテーション(例 `kanata.io/static-pod: "true"`)を付け、
`reconcilePod` がそれを検出して `validatePodSpec` をスキップする分岐が最小変更。

ただし hostNetwork の VM レベルでの実現方法が問題になる。kanata は 1 Pod = 1 VM(Apple
Containerization)で、VM のネットワークは `NATNetworkInterface`(vmnet SHARED モード)に
接続される(`ADR-0008`)。ホスト側のループバックやプライマリ NIC を VM の netns に
ブリッジする仕組みは現時点でない。

Containerization フレームワークで VM を Mac の netns に直接配置するには、
`NATNetworkInterface` の代わりに `BridgedNetworkInterface` または
ホスト netns sharing を使う必要がある。apple/container や containerization の
公開 API を確認する限り、現在のバージョン(0.33.4)には hostNetwork 相当の
`NetworkInterface` 実装が公開されていない。

つまり **VM レベルの hostNetwork 実現が未実証のブロッカー**であり、
static pod フラグの迂回だけでは動かない。

#### 改修範囲

| ファイル | 変更内容 |
|---|---|
| `Sources/PodController/PodController.swift` | `validatePodSpec` に static pod 迂回分岐 |
| `Sources/PodRuntime/PodRuntimeImpl.swift` (shim 起動) | VM にホスト NIC をアタッチする新 NetworkInterface 実装 |
| `Sources/kanata-pod-shim/` | CreatePod RPC 拡張: hostNetwork フラグを受け取り netns 設定を変える |
| `Sources/kanata/main.swift` | kubeconfig の apiserver URL を localhost に切り替える起動フロー |

#### 評価

- 難度: **高**。VM の hostNetwork 実現は containerization の未公開 API または C vmnet
  直叩きが必要で、スパイクなしには実現可否が不明。
- 致命的ブロッカー: **あり**。VM レベルの hostNetwork が containerization 0.33.4 で
  対応できるかどうかが不明(未実証)。
- 推奨度: **低**

---

### 案 B: vmnet 固定 IP 割当(推奨)

CP VM に vmnet サブネット内の固定 IP を割り当て、kanata の kubeconfig をその IP に向ける。
hostNetwork を使わず、既存の Pod 起動経路(NATNetworkInterface + 固定 IP)に乗る。

#### 到達経路の成立確認

- **kanata → CP VM (apiserver)**: kanata(Mac ホスト)と vmnet サブネット(`podSubnet`)の
  Pod VM は vmnet ブリッジを共有する。ADR-0008 で確認した通り、kanata-netd が
  VmnetNetwork を所有し、kanata 本体が `ServiceProxyController` でゲートウェイ IP
  (`.1`)に到達している実績がある。kanata から VM の固定 IP(例 `192.168.200.2`)への
  TCP 接続は同一 vmnet セグメント上の直接通信で成立する。
- **VM 間 (etcd ↔ apiserver など)**: 同一 vmnet セグメント内の VM 間通信は ADR-0008 の
  S5-4 (ping 5/5 PASS)で実証済み。CP コンポーネントを独立した VM に分けても通信できる。
- **apiserver → kanata kubelet**: apiserver が kanata の kubelet(`Node.status.addresses`
  に登録したホスト IP:10250)に接続するパスは既存の M1 以降の動作で成立している。

#### 固定 IP 割当の改修点

現在 `PodRuntimeImpl.allocatePodIP` は `.2`〜`.254` の動的払い出しを行う
(`Sources/PodRuntime/PodRuntimeImpl.swift:158`)。fixed IP はこの動的プールを避けた
アドレス(例 `.2`〜`.9` を static pod 専用予約レンジとする)を使い、
`PodSpec.podIP` に直接指定して `startPod` に渡す。

`StaticPodSource`(新モジュール)が static pod manifest を読む際、
`spec.hostIP` アノテーションまたはマニフェスト内のフィールドで固定 IP を指定できるようにする。
CP bootstrap スクリプト(c 担当)がアノテーションを付けたマニフェストを生成する。

#### 改修範囲

| ファイル / モジュール | 変更内容 |
|---|---|
| `Sources/StaticPodSource/` (新規) | manifest dir 監視 + Pod 生成 |
| `Sources/PodController/PodController.swift` | `StaticPodEventSource` を受け付ける DI 追加 |
| `Sources/PodRuntime/PodRuntimeImpl.swift` | 固定 IP のプール予約(reserveStaticIP) |
| `Sources/kanata/main.swift` | `--static-pod-path` CLI フラグ + StaticPodSource 初期化 |
| `Sources/KanataCore/KanataConfig.swift` | `staticPodPath: String?` フィールド追加 |

#### 評価

- 難度: **中**。既存の Pod 起動経路に乗り、vmnet・shim の変更は不要。
  新規は StaticPodSource モジュールと PodController への DI 追加のみ。
- 致命的ブロッカー: **なし**。vmnet セグメント内 VM→VM / ホスト→VM 通信は実証済み。
- 推奨度: **高**

---

## Decision

**案 B(vmnet 固定 IP)を採用する。**

理由:
- 案 A は VM レベルの hostNetwork 実現に未実証の containerization API 拡張が必要であり、
  スパイクなしにはブロッカーを解消できない。
- 案 B は既存の NATNetworkInterface / vmnet 経路をそのまま使い、kanata→VM TCP が
  同一セグメントで成立することは ADR-0008 の実証から推論できる。
- `PodSpec.podIP` による固定 IP 指定は GatewayVM が既に `podSubnet.1` で行っている
  実績がある(`GatewayVM.swift`)。

kubeconfig の apiserver URL は `https://<固定IP>:6443` に向ける。
kanata 自身の kubeconfig は static pod で起動した apiserver を向くため、
bootstrap 順序(先に PKI + manifest を置いてから kanata を起動)を CP bootstrap スクリプトが担う。

### CP Pod 構成方針: kubeadm 準拠 4 独立 Pod + per-VM 固定 IP

**kubeadm と同様に 4 つの独立した static pod として CP コンポーネントを起動する。**
各コンポーネントが 1 Pod = 1 VM を占有する。固定 IP を割り当てるのは apiserver と etcd のみ。
controller-manager / scheduler は apiserver のクライアントであり、固定 IP 不要(`kanata.io/static-pod-ip` アノテーションなし)。

```
kube-apiserver Pod    (固定 IP: 192.168.200.2) — 0.0.0.0:6443
etcd Pod              (固定 IP: 192.168.200.3) — 0.0.0.0:2379
                       apiserver → etcd 192.168.200.3:2379
kube-controller-manager Pod (固定 IP なし) → apiserver 192.168.200.2:6443
kube-scheduler Pod          (固定 IP なし) → apiserver 192.168.200.2:6443
kanata (Mac ホスト)         → apiserver 192.168.200.2:6443
```

**apiserver→etcd の通信は etcd VM の固定 IP `192.168.200.3:2379` を指す。`127.0.0.1` ではない。**
VM 間通信(apiserver→etcd)は ADR-0008 S5-4 の同一 vmnet セグメント内 ping 5/5 PASS を根拠とするが、TCP 疎通は M13 e2e で初めて実機確認される。

#### kubeadm manifest との差異

kubeadm が生成する manifest には `hostNetwork: true` と `hostPath`(PKI ファイルマウント)が
含まれており、どちらも現行 kanata のスコープ外である。M13 では **static pod 限定の許容**として扱う:

- `hostNetwork: true`: static pod 由来の Pod(`kanata.io/static-pod: "true"` アノテーション)に
  限り `validatePodSpec` の hostNetwork チェックを迂回する。ただし VM 側では実際に
  hostNetwork を実現するのではなく、vmnet 固定 IP で代替する(アノテーションは
  「hostNetwork 要求を固定 IP で読み替える」フラグとして機能する)。
- `hostPath`(PKI): **案 C(virtiofs hostPath 共有)を採用する**。Mac ホストの PKI ディレクトリ
  (例 `/etc/kanata/pki`)を virtiofs でマウントし、CP VM 内の `/etc/kubernetes/pki` に対応させる。
  kanata の hostPath allowlist に PKI パスを追加し、static pod 限定で virtiofs マウントを許可する。

#### 固定 IP の割当レンジ

| 用途 | IP | 備考 |
|---|---|---|
| GatewayVM | `192.168.200.1` | vmnet ブリッジ GW |
| kube-apiserver | `192.168.200.2` | `kanata.io/static-pod-ip` で固定 |
| etcd | `192.168.200.3` | `kanata.io/static-pod-ip` で固定 |
| 予約(CP 拡張用) | `.4`〜`.9` | 未使用 |
| 通常 Pod 動的払い出し | `.10`〜`.254` | PodRuntimeImpl 動的割当 |

controller-manager / scheduler は固定 IP なし(apiserver のクライアントのみ。`kanata.io/static-pod-ip` アノテーション不要)。
固定 IP は manifest の `kanata.io/static-pod-ip` アノテーションで指定し、
PodController が `PodSpec.podIP` に注入する。

### mirror pod 方針

- apiserver が利用可能な場合、static pod 起動後に `kubernetes.io/config.mirror` アノテーション
  付きの mirror pod を POST する。
- apiserver が不在でも kanata は動作し続ける(best-effort)。
- mirror pod の `metadata.name` = `<static-pod-name>-<nodeName>`(kubelet 準拠)。
- mirror pod の UID は `StaticPodSource` が生成した安定した UUID を使う(manifest の内容を
  sha256 ハッシュして決定論的に生成)。

---

## Consequences

- `hostNetwork` は通常 Pod では引き続きスコープ外。static pod に限り `validatePodSpec` を迂回するが、VM 側は vmnet 固定 IP で代替する(実際のホスト netns 共有は行わない)。
- kanata の kubeconfig は CP 起動後に差し替えるか、起動時フラグ `--kubeconfig` で
  CP apiserver を指す kubeconfig を渡す。既存の `--kubeconfig` フラグがそのまま使える。
- etcd データは Pod VM 内の emptyDir 相当(VM 再起動で消える)を M13 では許容する。
  永続化(hostPath allowlist / virtiofs)は将来マイルストーンで対応。
- 固定 IP は GatewayVM(`.1`)/ apiserver(`.2`)/ etcd(`.3`)/ 予約(`.4`〜`.9`)と明示的に分離する。通常 Pod の動的 IP 払い出しは `.10`〜`.254` とし、衝突を防ぐ。controller-manager / scheduler は動的払い出しレンジを使用する。
- **VM↔VM TCP 到達(apiserver→etcd:2379)が load-bearing**: apiserver VM(`192.168.200.2`)が
  etcd VM(`192.168.200.3:2379`)に TCP 接続できることが CP 全体の前提になる。
  ADR-0008 S5-4 で ping(ICMP)は実証済みだが、TCP は未実機確認。
  e2e-m13 で初めて検証される最大のリスク点。失敗した場合は vmnet ルーティング設定の見直しが必要。
- **VM 4 台分のメモリ**: CP を 4 独立 Pod(etcd/apiserver/controller-manager/scheduler)で
  起動すると、Mac ホスト上に CP 用の Linux VM が 4 台追加で立ち上がる。各 VM のメモリは
  最低でも etcd: 256 MB、apiserver: 512 MB、cm/scheduler: 各 256 MB 程度が必要で、
  合計 ~1.3 GB 以上の追加メモリ圧力が生じる。開発機スペックによっては制約になりうる。
- PKI 配送は**案 C(virtiofs hostPath 共有)を採用。bootstrap が `cp-bootstrap.sh` で実装済み**。Mac ホストの PKI ディレクトリを virtiofs で各 CP VM の `/etc/kubernetes/pki` にマウントする。kanata hostPath allowlist への PKI パス追加が必要。
- e2e(e2e-m13.sh)は kind に依存せず、kanata + 自前 CP で `kubectl get nodes` を通す
  最小構成を検証する。

---

## 追記 — CP static pod manifest の Resource Bundle 埋め込み(M16 対応)

- Date: 2026-06-18
- Status: Accepted

### 背景と動機

M13 では `cp-bootstrap.sh` の heredoc が CP static pod manifest を `$STATIC_POD_DIR` に
生成し、kanata が `--static-pod-path` でそのディレクトリを読んでいた。
この方式には以下の課題がある:

- kanata 起動前にスクリプトを手動実行する必要があり、デフォルト起動フローが煩雑。
- manifest とバイナリのバージョンが分離していて、バージョン不整合が生じやすい。

### 決定内容

**CP static pod manifest 4 本を kanata の Resource Bundle として埋め込み、
起動時にデフォルトで materialize して読み込む。**

#### 埋め込みファイル

```
Sources/kanata/Resources/control-plane/
  etcd.yaml
  kube-apiserver.yaml
  kube-controller-manager.yaml
  kube-scheduler.yaml
```

4 ファイルは `cp-bootstrap.sh` の heredoc 本文と同一内容で、
シェル変数だけを以下のプレースホルダトークンに置換してある:

| シェル変数 | プレースホルダ |
|---|---|
| `${CP_APISERVER_IP}` | `{{CP_APISERVER_IP}}` |
| `${CP_ETCD_IP}` | `{{CP_ETCD_IP}}` |
| `${PKI_DIR}` | `{{PKI_DIR}}` |
| `${K8S_VERSION}` | `{{K8S_VERSION}}` |
| `${ETCD_VERSION}` | `{{ETCD_VERSION}}` |

#### 起動時フロー(デフォルト: `--control-plane on`)

1. kanata は起動時に `ControlPlaneStaticPods.materialize(into:parameters:logger:)` を呼び出す。
2. `Bundle.module` の `control-plane/*.yaml` を読み、5 トークンを実引数で置換する。
3. 置換後のファイルを `--cp-manifest-dir`(デフォルト `~/.kanata/static-pods`)に書き出す。
4. そのディレクトリを `StaticPodSource` に渡して CP コンポーネントを起動する。

#### 優先順位

以下の 3 軸で決定する(上が優先):

| 条件 | 動作 |
|---|---|
| `--static-pod-path` が明示指定 | 埋め込み materialize を **行わず**、指定ディレクトリをそのまま使う |
| `--control-plane on`(デフォルト) | 埋め込みテンプレートを `--cp-manifest-dir` へ materialize して使う |
| `--control-plane off` | static pod を無効にする(CP を起動しない) |

`--static-pod-path` 明示指定は最高優先であり、`--control-plane` の設定によらず埋め込み処理をスキップする。

#### CLI フラグ一覧

| フラグ | デフォルト | 説明 |
|---|---|---|
| `--control-plane` | `on` | `on` で埋め込み CP を使う。`off` で CP なし |
| `--cp-pki-dir` | `~/.kanata/pki` | PKI ファイルのディレクトリ(`{{PKI_DIR}}` に代入) |
| `--cp-manifest-dir` | `~/.kanata/static-pods` | materialize 先ディレクトリ |
| `--cp-apiserver-ip` | `` (podSubnet から `.2` を導出) | apiserver VM の固定 IP |
| `--cp-etcd-ip` | `` (podSubnet から `.3` を導出) | etcd VM の固定 IP |
| `--cp-k8s-version` | `v1.36.0` | K8s コンポーネントのイメージタグ |
| `--cp-etcd-version` | `3.5.16-0` | etcd のイメージタグ |

#### 責務分界

| 責務 | 担当 |
|---|---|
| CP static pod manifest の materialize | kanata 本体(`ControlPlaneStaticPods.swift`) |
| PKI/kubeconfig 生成(openssl) | `cp-bootstrap.sh` の PKI 部(変更なし) |
| bootstrap token 登録 | `cp-bootstrap.sh` + e2e スクリプト(変更なし) |

`cp-bootstrap.sh` は PKI/kubeconfig 生成のみを担う。
manifest 生成は kanata 本体(`ControlPlane` ターゲット)へ移管済みであり、
`cp-bootstrap.sh` の manifest 生成 heredoc は削除された。

### Consequences

- kanata のデフォルト起動で CP が立ち上がるため、`cp-bootstrap.sh` は PKI/kubeconfig 生成のみを
  事前に実行すればよい(manifest 生成不要)。
- `e2e-m13.sh` は埋め込みデフォルト経路(`--control-plane on`)に切り替え済み。
  `--static-pod-path` による明示指定は引き続き動作するが、e2e での利用はなくなった。
- `cp-bootstrap.sh` の manifest 生成 heredoc は削除済みであり、二重管理は解消された。
- バイナリに manifest が含まれるため、テンプレート変更はバイナリ再ビルドが必要になる。
  これはバージョン整合が自然に取れるトレードオフとして受け入れる。
