# kanata 設定リファレンス

kanata の全 CLI フラグを網羅する。
フラグ名・デフォルト値・説明はソースコード (`Sources/kanata/KanataCommand.swift`) から直接引用している。

---

## 動作モードの切り替え

kanata には 2 つの動作モードがある。モードは `--control-plane` と `--kubeconfig` の組み合わせで決まる。

### self-host モード（デフォルト）

`--control-plane on`（デフォルト）かつ `--kubeconfig` を指定しない場合。

kanata 起動時に PKI と kubeconfig を自動生成し、コントロールプレーン（kube-apiserver / etcd / CoreDNS）を自身の VM 上で立ち上げる。

| 項目 | パス / 値 |
|---|---|
| PKI ディレクトリ | `~/.kanata/pki/` |
| admin kubeconfig | `~/.kanata/admin.kubeconfig` |
| ユーザーの kubectl 向け kubeconfig | `~/.kube/config`（context `kanata` を非破壊追記） |
| cluster 名 | `kanata` |
| context 名 | `kanata` |
| user 名 | `kanata-admin` |
| apiserver URL | `https://192.168.210.2:6443`（本番 pod-subnet: `192.168.210.0` の場合） |

接続コマンド:

```bash
kubectl --context kanata get nodes
# または context を切り替えてから
kubectl config use-context kanata
kubectl get nodes
```

生成は冪等。kanata を再起動しても `~/.kanata/pki` と `~/.kube/config` の既存内容は保たれる。
`~/.kube/config` の `current-context` は変更されない。

### 外部クラスタ参加モード

`--kubeconfig <パス>` を明示指定した場合、または `--control-plane off` の場合。

既存のクラスタに worker node として参加する。PKI・kubeconfig の自動生成は一切行わない。

```bash
# 既存クラスタへの参加（M1〜M19 と同じ挙動）
kanata \
  --control-plane off \
  --kubeconfig /path/to/kubeconfig
```

---

## kanata

### 基本フラグ

| フラグ | デフォルト値 | 説明 |
|---|---|---|
| `--kernel-path` | `.artifacts/kernel/vmlinux` | Pod VM に使う Linux カーネルイメージのパス |
| `--node-name` | `$(hostname)` | クラスタに登録するノード名。省略時はホスト名を使用 |
| `--kubeconfig` | `~/.kube/config` | kubeconfig ファイルのパス。未指定（デフォルト）かつ `--control-plane on` の場合は self-host モードとみなし、kanata 起動時に `~/.kanata/admin.kubeconfig` を自動生成してそちらを接続先に使う（`KanataCommand.defaultKubeconfigPath` 定数で判定） |
| `--kubelet-port` | `10250` | kubelet HTTPS ポート番号 |
| `--kube-context` | `""` (現在のコンテキスト) | 使用する Kubernetes コンテキスト名。空の場合は `current-context` を使用 |
| `--artifacts-dir` | `.artifacts` | OCI イメージキャッシュと rootfs イメージのディレクトリ |
| `--run-dir` | `~/.kanata/run` | 実行ディレクトリ(PID ファイル等) |
| `--pod-subnet` | `192.168.200.0` | Pod IP 払い出しに使う vmnet サブネットベースアドレス(例: `192.168.200.0`) |
| `--nat-kernel-path` | `.artifacts/nat-kernel/vmlinux` | ゲートウェイ VM 用 NAT カーネルイメージのパス |

### 認証・認可フラグ

| フラグ | デフォルト値 | 説明 |
|---|---|---|
| `--auth-mode` | `none` | 認証モード。`none`: 全エンドポイント無認証、`enforce`: Bearer token を TokenReview API で検証、`rbac`: TokenReview + SubjectAccessReview で 403 も返す |

### CSR・bootstrap フラグ

| フラグ | デフォルト値 | 説明 |
|---|---|---|
| `--csr-mode` | `off` | kubelet serving 証明書の取得方法。`off`: 自己署名証明書、`on`: Kubernetes kubelet-serving CSR で CA 署名証明書を取得 |
| `--bootstrap-mode` | `off` | ノード identity の bootstrap 方式。`off`: admin kubeconfig を使用、`on`: bootstrap token でクライアント CSR を提出して node client cert を取得 |
| `--bootstrap-token` | `""` | bootstrap token(`--bootstrap-mode on` 時に必須)。`kubeadm token create --ttl=0` で生成した `<id>.<secret>` 形式 |

### static pod フラグ

| フラグ | デフォルト値 | 説明 |
|---|---|---|
| `--static-pod-path` | `""` (無効) | static pod manifest を監視するディレクトリ。指定しない場合は static pod 機能を無効にする。指定した場合は `--control-plane` の設定に関係なく埋め込み展開をスキップする |

### コントロールプレーン(CP)フラグ

埋め込まれた CP static pod manifest を起動時に展開する機能の設定。

| フラグ | デフォルト値 | 説明 |
|---|---|---|
| `--control-plane` | `on` | 埋め込み CP manifest の展開。`on`: 埋め込みテンプレートを `--cp-manifest-dir` に展開して起動、`off`: 埋め込み展開を行わない |
| `--cp-manifest-dir` | `~/.kanata/static-pods` | 埋め込み CP manifest を展開するディレクトリ(`--control-plane on` 時のみ使用) |
| `--cp-pki-dir` | `~/.kanata/pki` | CP コンポーネントが参照する PKI ディレクトリ(証明書・kubeconfig) |
| `--cp-apiserver-ip` | `""` (podSubnet の `.2` を導出) | kube-apiserver Pod の固定 IP。省略時は `podSubnet` の第3オクテットまでを使い `.2` を付加(例: `192.168.200.2`) |
| `--cp-etcd-ip` | `""` (podSubnet の `.3` を導出) | etcd Pod の固定 IP。省略時は `podSubnet` から `.3` を付加(例: `192.168.200.3`) |
| `--cp-k8s-version` | `v1.36.0` | kube-apiserver / kube-controller-manager / kube-scheduler のイメージバージョンタグ |
| `--cp-etcd-version` | `3.5.16-0` | etcd のイメージバージョンタグ |

### CoreDNS フラグ

| フラグ | デフォルト値 | 説明 |
|---|---|---|
| `--cp-dns-ip` | `""` (podSubnet の `.4` を導出) | CoreDNS Pod の固定 IP。省略時は `podSubnet` から `.4` を付加(例: `192.168.200.4`) |
| `--cp-dns-config-dir` | `""` (`<runDir>/coredns` を使用) | CoreDNS 設定ファイル(`Corefile`, `cluster.hosts`)を格納するホスト側ディレクトリ |
| `--cp-coredns-version` | `1.12.1` | CoreDNS のイメージバージョンタグ |

---

## 設定例

### self-host モード（デフォルト）

`kanata create cluster dev` で launchd から自動起動される構成。追加の引数は不要。

```bash
# launchd plist のデフォルト起動と等価（引数なし = self-host モード）
kanata \
  --kernel-path $(brew --prefix)/share/kanata/kernel/vmlinux \
  --nat-kernel-path $(brew --prefix)/share/kanata/nat-kernel/vmlinux \
  --pod-subnet 192.168.210.0
```

### 外部クラスタに接続するだけの用途(CP 無効)

```bash
kanata \
  --control-plane off \
  --kubeconfig /path/to/kubeconfig
```

### PKI・IP を変更して CP を起動

```bash
kanata \
  --cp-pki-dir     ~/.kanata/pki \
  --cp-manifest-dir ~/.kanata/static-pods \
  --cp-apiserver-ip 192.168.200.2 \
  --cp-etcd-ip     192.168.200.3 \
  --cp-k8s-version  v1.36.0 \
  --cp-etcd-version 3.5.16-0
```

### node identity + kubelet-serving CSR を有効にした本番相当の設定

```bash
kanata \
  --auth-mode rbac \
  --csr-mode on \
  --bootstrap-mode on \
  --bootstrap-token <id>.<secret>
```

---

---

## マルチノード構成 (ADR-0023)

`kanata create cluster` に `--config <yaml>` を渡すことで、1クラスタ内に複数の仮想ノードを宣言できる。
kind 互換の YAML フォーマットを使用する。設計上は 1プロセス・1 vmnet 予約のまま N 論理ノードを収容する。

> **Note**: マルチノード機能(per-node GatewayVM・ノード跨ぎ通信・ClusterIP/egress)は実装進行中。
> 現時点で確定・実装済みの部分は `--config` による ClusterDescriptor 永続化とノード命名規則のみ。
> ClusterIP、DNS 解決、pod egress の実機検証は N-17 統合完了後に行う。

### クラスタ設定ファイル (kind 互換)

```yaml
# cluster.yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane   # 暗黙ホスト CP (省略可)
  - role: worker
  - role: worker
```

受理するフィールド (v1):

| フィールド | 説明 |
|---|---|
| `kind` | `Cluster` のみ受理 |
| `apiVersion` | `kind.x-k8s.io/v1alpha4`(緩く許容) |
| `nodes[].role` | `control-plane` または `worker` |

未知フィールド(`nodes[].labels`, `networking.*` 等)は警告を出して無視する。
kind の設定ファイルをそのまま渡せることを意図している。

### クラスタ作成

```bash
kanata create cluster dev --config cluster.yaml

# 設計上の期待出力 (実装完成後)
kubectl --context kanata-dev get nodes
# NAME            STATUS   ROLES           AGE
# <host>          Ready    control-plane   1m
# dev-worker      Ready    <none>          1m
# dev-worker2     Ready    <none>          1m

# 現時点で確認できること: get clusters でノード数が表示される
kanata get clusters
# NAME   NODES   ...
# dev    3       ...
```

### ノード命名規則

| ノード | 名前 |
|---|---|
| control-plane | `--node-name` フラグ(デフォルト: ホスト名) |
| worker 1 件目 | `<cluster>-worker` |
| worker 2 件目以降 | `<cluster>-worker2`, `<cluster>-worker3`, … |

### ポート・IP の割当 (設計値)

| リソース | 割当 |
|---|---|
| kubelet ポート (control-plane) | `KubeletPortAllocator` が割り当てた base ポート |
| kubelet ポート (worker i) | base + i |
| GatewayVM IP (control-plane) | `podSubnet.5` |
| GatewayVM IP (worker i) | `podSubnet.(5+i)` |

### 後方互換

`--config` を省略した場合は従来どおり 1 ノード(ホスト CP のみ)で起動する。
既存の `kanata create cluster <name>` コマンドは引数変更なしで使用できる。

### 制約事項

- 全仮想ノードは同一物理ホスト・同一ホスト IP で動作する(ノード障害の物理分離は再現しない)。
- ノード数に比例して GatewayVM(microVM)が増えるため、メモリ消費が増加する。
- `role: control-plane` は高々 1 件まで(HA CP は将来対応)。
- GatewayVM が停止すると当該ノードの pod ネットワークが機能しない(開発用途の割り切り)。

詳細: [../adr/0023-virtual-multi-node.md](../adr/0023-virtual-multi-node.md)

---

## 関連ドキュメント

- [運用ガイド](operations.md) — launchd 運用・ログ・デーモン再起動
- [トラブルシューティング](troubleshooting.md) — よくある失敗と FAQ
- [getting-started](getting-started.md) — インストールとクイックスタート
