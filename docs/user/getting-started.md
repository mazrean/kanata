# はじめに

macOS (Apple Silicon) ホストで Kubernetes クラスタを起動し、`kubectl` から操作できる状態にするまでの最短手順。

## 前提条件

- macOS 26 (Tahoe) 以上、Apple Silicon (arm64)

> Kubernetes 1.36 以上が必要な理由は [ネットワーク](./networking.md) を参照。

## 動作モードの概要

kanata には 2 つの動作モードがある。

| モード | 条件 | 用途 |
|---|---|---|
| **self-host モード**（デフォルト） | `kanata create cluster <name>` で作成 | kanata 自身がコントロールプレーンを立ち上げる。PKI・kubeconfig を自動生成 |
| **外部クラスタ参加モード** | `--kubeconfig <パス>` を明示指定 | 既存のクラスタに worker node として参加する。PKI・kubeconfig の自動生成は行わない |

このガイドでは**self-host モード**（デフォルト）を前提に説明する。外部クラスタへの接続方法は [設定](./configuration.md) を参照。

## 1. インストール

```bash
brew tap mazrean/tap
brew install mazrean/tap/kanata
```

`brew install` が完了しても kanata は何も自動起動しない。クラスタは次のステップで作成する。

詳細は [インストール](./installation.md) を参照。

## 2. クラスタを作成する

```bash
kanata create cluster dev
```

実行すると次の処理が自動的に行われる。

1. サブネット・kubelet ポートを割り当て `~/.kanata/clusters/dev/cluster.json` に保存
2. PKI 一式を `~/.kanata/clusters/dev/pki/` に生成（冪等）
3. admin kubeconfig を `~/.kanata/clusters/dev/admin.kubeconfig` に生成
4. `~/.kube/config` に context `kanata-dev` を非破壊追記
   - 既存の cluster / context / ユーザーはすべて温存
   - `current-context` は変更しない
5. launchd に `io.kanata.netd.dev` と `io.kanata.kanata.dev` を登録・起動

> 初回起動時、macOS がシステム権限 (vmnet フレームワーク) の許可を求める場合がある。
> システム環境設定 → プライバシーとセキュリティ で許可すること。

VM 起動とコントロールプレーン（kube-apiserver, etcd, CoreDNS）の初期化が完了するまで 1〜2 分かかる。

起動状況を確認するには:

```bash
tail -f /tmp/kanata-dev.log
```

## 3. kubectl から接続する

context が追記されたら次のコマンドで kanata クラスタを操作できる。

```bash
kubectl --context kanata-dev get nodes
```

context を既定にしたい場合:

```bash
kubectl config use-context kanata-dev
# 以降は --context kanata-dev を省略可
kubectl get nodes
```

kanata を起動したホストのノード名（デフォルトはホスト名）が `Ready` になるまで待つ。通常 1〜2 分かかる。

## 4. サンプル Pod を起動

kanata ノードには toleration が必要。以下のマニフェストを適用する。

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: hello-kanata
spec:
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
      effect: NoSchedule
  containers:
    - name: hello
      image: alpine:3.20
      command: ["sh", "-c", "echo hello from kanata && sleep 3600"]
```

```bash
kubectl --context kanata-dev apply -f hello-kanata.yaml
kubectl --context kanata-dev get pod hello-kanata -w
```

`Running` になったらログを確認する。

```bash
kubectl --context kanata-dev logs hello-kanata
# hello from kanata
```

## 次のステップ

- [インストール](./installation.md) — クラスタ管理コマンド・移行手順の詳細
- [設定](./configuration.md) — self-host / 外部クラスタ参加の切り替え、ポート、サブネットなどの変更方法
- [ネットワーク](./networking.md) — ClusterIP / クラスタ DNS の仕組みとスコープ外事項
- [トラブルシュート](./troubleshooting.md) — ノードが Ready にならない場合など
