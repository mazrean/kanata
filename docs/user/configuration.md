# kanata 設定リファレンス

kanata (`kanata`) と kanata-netd (`kanata-netd`) の全 CLI フラグを網羅する。
フラグ名・デフォルト値・説明はソースコード (`Sources/kanata/KanataCommand.swift`, `Sources/kanata-netd/main.swift`) から直接引用している。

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
| `--shim-binary` | `""` (kanata と同ディレクトリの `kanata-pod-shim`) | kanata-pod-shim バイナリのパス。空の場合は kanata 本体と同ディレクトリを使用 |
| `--artifacts-dir` | `.artifacts` | OCI イメージキャッシュと rootfs イメージのディレクトリ |
| `--run-dir` | `~/.kanata/run` | shim ソケット・PID ファイル用の実行ディレクトリ |
| `--pod-subnet` | `192.168.200.0` | Pod IP 払い出しに使う vmnet サブネットベースアドレス(例: `192.168.200.0`) |
| `--netd-service` | `io.kanata.netd` | kanata-netd の launchd Mach サービス名 |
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

## kanata-netd

kanata-netd は vmnet ネットワークオーナープロセス。launchd Mach サービス(`io.kanata.netd`)として動作し、vmnet blob を XPC 経由で配布する。

| フラグ | デフォルト値 | 説明 |
|---|---|---|
| `--subnet` | `192.168.200.0` | vmnet サブネット(`x.x.x.0` 形式) |
| `--mask` | `255.255.255.0` | サブネットマスク |

> **注意**: vmnet は要求したサブネットと実際に割り当てられるサブネットが異なる場合がある(既存ルートとの衝突等)。kanata-netd は実際に割り当てられたサブネット(actual subnet)を権威として配布し、kanata 本体が起動時に `--pod-subnet` の値を実 subnet に自動整合する。

---

## 設定例

### self-host モード（デフォルト）

`brew install` 後に launchd から自動起動される構成。追加の引数は不要。

```bash
# launchd plist のデフォルト起動と等価（引数なし = self-host モード）
kanata \
  --kernel-path $(brew --prefix)/share/kanata/kernel/vmlinux \
  --nat-kernel-path $(brew --prefix)/share/kanata/nat-kernel/vmlinux \
  --shim-binary $(brew --prefix)/bin/kanata-pod-shim \
  --pod-subnet 192.168.210.0 \
  --netd-service io.kanata.netd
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

## 関連ドキュメント

- [運用ガイド](operations.md) — launchd 運用・ログ・デーモン再起動
- [トラブルシューティング](troubleshooting.md) — よくある失敗と FAQ
- [getting-started](getting-started.md) — インストールとクイックスタート
