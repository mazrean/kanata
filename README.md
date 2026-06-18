# kanata

macOS (Apple Silicon) ホストを Kubernetes クラスタのワーカーノードとして参加させる Swift 製ノードエージェント。

- 1 Pod = 1 軽量 Linux VM(Apple Containerization フレームワーク)
- kubelet 互換 API(Node 登録 / Lease / Pod 実行 / logs / exec / stats)を Swift でフルスクラッチ実装
- Service (ClusterIP) / クラスタ DNS はゲートウェイ VM 内の kube-proxy + CoreDNS で実現

## インストール (Homebrew)

macOS 26 / Apple Silicon 環境では Homebrew でインストールできる。

**前提条件**

| 項目 | 要件 |
|---|---|
| OS | macOS 26 (Tahoe) 以上 |
| アーキテクチャ | Apple Silicon (arm64) 必須。Intel Mac は非対応 |

```bash
# tap を追加してインストール
brew tap mazrean/tap
brew install mazrean/tap/kanata
```

`brew install` が完了すると、kanata-netd と kanata は launchd に自動登録・起動される。手動で `launchctl` を実行する必要はない。

> 初回起動時、macOS がシステム権限 (vmnet フレームワーク) の許可を求める場合がある。システム環境設定 → プライバシーとセキュリティ で許可すること。

**ログの確認**

```bash
tail -f /tmp/kanata.log        # kanata メインデーモン
tail -f /tmp/kanata-netd.log   # kanata-netd
```

**起動状態の確認**

```bash
launchctl print gui/$(id -u)/io.kanata.kanata
launchctl print gui/$(id -u)/io.kanata.netd
```

**アンインストール**

`brew uninstall` の前に launchd 登録を解除すること。

```bash
launchctl bootout gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.kanata.plist
launchctl bootout gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.netd.plist
brew uninstall mazrean/tap/kanata
```

---

## 必要環境

| 項目 | 要件 |
|---|---|
| OS | macOS 26 以上(Apple Silicon) |
| Xcode | Xcode 26 以上(Swift 6.2 以上)、または **CLT 26.5** でも代替可(`export DEVELOPER_DIR=/Library/Developer/CommandLineTools`) |
| Kubernetes | **1.36 以上**(下記参照) |
| その他ツール | mise(kind 0.32.0 / kubectl 1.36.1 / protoc 31 を管理)、Docker(kind クラスタ用) |

### Kubernetes 1.36+ が必要な理由

kanata の kubelet 実装は `v5.channel.k8s.io` WebSocket コーデックのみを提供し、SPDY/3.1 を実装しない。K8s 1.35 以前の apiserver は exec/attach のバックエンド接続に SPDY を使うため、kanata と通信できない。

K8s 1.36 で KEP-4006 Phase 2(`ExtendWebSocketsToKubelet`)が Beta・デフォルト有効になり、kubelet が `Node.status.declaredFeatures` に `"ExtendWebSocketsToKubelet"` を宣言すると apiserver が WebSocket パススルーで接続するようになった。kanata はこの機能に依存する(スパイク S3 で実証)。

## CP(コントロールプレーン)埋め込み起動

kanata はデフォルトで CP static pod を埋め込みリソースから起動する。
無効化するには `--control-plane off` を指定する。

```bash
# デフォルト動作: 埋め込みテンプレートから manifest を生成して CP を起動
kanata --kubeconfig ~/.kanata/m13-cp.kubeconfig

# CP を無効化して外部クラスタに接続するだけの用途
kanata --control-plane off --kubeconfig /path/to/kubeconfig

# PKI ディレクトリや IP を変更したい場合
kanata \
  --cp-pki-dir     ~/.kanata/pki \
  --cp-manifest-dir ~/.kanata/static-pods \
  --cp-apiserver-ip 192.168.200.2 \
  --cp-etcd-ip     192.168.200.3 \
  --cp-k8s-version  v1.36.0 \
  --cp-etcd-version 3.5.16-0
```

PKI/kubeconfig は事前に `e2e/cp-bootstrap.sh` で生成する必要がある(openssl 依存)。
`cp-bootstrap.sh` は PKI・kubeconfig のみを生成し、manifest 生成は kanata が起動時に自動で行う。

`--static-pod-path` を明示指定した場合は埋め込みを使わず、指定ディレクトリの manifest をそのまま使う。

## スコープ外

以下の機能は kanata の対象外。指定された場合は Pod を `Failed` にして Event を記録する:

- NetworkPolicy
- CSI ボリューム / device plugin
- hostNetwork / hostPID / hostIPC
- privileged コンテナ / capabilities / seccomp / SELinux(指定時は Pod Failed + Event)
- hostPath(将来 allowlist 方式でのみ検討)
- 他ノードからの Pod IP 直接到達(Pod IP は Mac ローカルの vmnet サブネット内)
- SPDY / K8s 1.35 以前のクラスタへの接続

ConfigMap / Secret / emptyDir / downwardAPI / projected ボリュームは M3 で対応する。

## マイルストーン

| M | 内容 | 受け入れ基準 |
|---|------|--------------|
| M0 | スパイク S1–S4 | docs/spikes/ に結果と判断を記録 |
| M1 | Node 登録 + Lease | `kubectl get nodes` で Ready、kanata 停止で NotReady 遷移 |
| M2 | 単一コンテナ Pod 実行 | toleration 付き Pod が Running、`kubectl get pod -o wide` に Pod IP |
| M3 | Pod 機能完備 | multi-container / initContainers / env / ConfigMap / Secret / emptyDir / downwardAPI |
| M4 | logs | `kubectl logs -f` |
| M5 | exec / attach / portforward | `kubectl exec -it` で対話シェル |
| M6 | restartPolicy / probes / graceful termination | CrashLoop 再現、readiness 反映、SIGTERM 猶予 |
| M7 | ゲートウェイ VM | Pod から `<svc>.<ns>` 解決と ClusterIP 通信。NodePort はホスト到達 |
| M8 | 運用品質 | kubectl top(/metrics/resource)、イメージ GC、デーモン再起動後の Pod 状態復元 |

## リポジトリ構成

```
.
├── Sources/
│   ├── kanata/           # メインデーモン
│   ├── kanata-pod-shim/  # Pod VM シムプロセス
│   ├── KanataCore/       # 共有ライブラリ
│   ├── KanataShimAPI/    # shim.proto + 生成コード
│   ├── NodeController/   # Node 登録 / Lease
│   ├── PodController/    # Pod watch + reconciler
│   ├── PodRuntime/       # VM ライフサイクル
│   ├── KubeletServer/    # kubelet HTTP/WebSocket サーバ
│   ├── GatewayVM/        # ゲートウェイ VM 管理
│   └── spikes/           # M0 スパイク(ADR 採択後に削除)
├── Tests/
├── docs/
│   ├── adr/              # アーキテクチャ決定記録
│   └── spikes/           # スパイク結果レポート
├── e2e/kind/             # kind クラスタ定義
├── signing/              # コード署名 entitlements
├── images/gateway/       # ゲートウェイ VM コンテナイメージ
├── .artifacts/
│   ├── kernel/           # kata prebuilt カーネル(make fetch-kernel でダウンロード)
│   └── nat-kernel/       # gateway VM 用 NAT カーネル(make build-nat-kernel でビルド)
├── Package.swift
├── Makefile
└── .mise.toml
```

## 開発セットアップ

```bash
# ツールチェーン: CLT 26.5 を使う場合
export DEVELOPER_DIR=/Library/Developer/CommandLineTools

# mise ツールのインストール + kata カーネルのダウンロード
make bootstrap

# ゲートウェイ VM 用 NAT カーネルをビルド(Docker 必要、初回のみ)
make fetch-nat-kernel-source
make build-nat-kernel

# ビルド + コード署名
make build

# ユニットテスト
make test

# kind クラスタ起動(S3/S4 スパイク実行前に必要)
make kind-up
```

### ゲートウェイ VM カーネルについて

kata prebuilt カーネルは `CONFIG_NF_NAT` が無効のため、ゲートウェイ VM での DNAT/masquerade
が動作しない。`make build-nat-kernel` で `containerization` upstream の `kernel/config-arm64`
(NAT モジュール有効)を使って linux-6.18.5 をビルドする (Docker が必要、所要時間 ~10 分)。
成果物: `.artifacts/nat-kernel/vmlinux`。詳細: `docs/adr/0005-gateway-vm-networking.md`

## ドキュメント

| ガイド | 内容 |
|---|---|
| [ユーザーガイド](./docs/user/README.md) | インストール・設定・運用・ネットワーク・トラブルシュート |
| [開発者ガイド](./docs/dev/README.md) | アーキテクチャ・ビルド・テスト・コントリビュート |
