# はじめに

macOS (Apple Silicon) ホストで Kubernetes クラスタを起動し、`kubectl` から操作できる状態にするまでの最短手順。

## 前提条件

- macOS 26 (Tahoe) 以上、Apple Silicon (arm64)

> Kubernetes 1.36 以上が必要な理由は [ネットワーク](./networking.md) を参照。

## 動作モードの概要

kanata には 2 つの動作モードがある。

| モード | 条件 | 用途 |
|---|---|---|
| **self-host モード**（デフォルト） | `--control-plane on`（デフォルト）かつ `--kubeconfig` 未指定 | kanata 自身がコントロールプレーンを立ち上げる。PKI・kubeconfig を自動生成 |
| **外部クラスタ参加モード** | `--kubeconfig <パス>` を明示指定 | 既存のクラスタに worker node として参加する。PKI・kubeconfig の自動生成は行わない |

このガイドでは**self-host モード**（デフォルト）を前提に説明する。外部クラスタへの接続方法は [設定](./configuration.md) を参照。

## 1. インストール

```bash
brew tap mazrean/tap
brew install mazrean/tap/kanata
```

`brew install` が完了した時点で kanata-netd と kanata は launchd に自動登録・起動されている。手動での `launchctl` 実行は不要。

詳細は [インストール](./installation.md) を参照。

> 初回起動時、macOS がシステム権限 (vmnet フレームワーク) の許可を求める場合がある。
> システム環境設定 → プライバシーとセキュリティ で許可すること。

## 2. PKI と kubeconfig の自動生成を待つ

self-host モードでは kanata の初回起動時に次の処理が自動的に行われる。

1. PKI 一式を `~/.kanata/pki` に生成（2 回目以降はスキップ、冪等）
2. admin kubeconfig を `~/.kanata/admin.kubeconfig` に生成
3. `~/.kube/config` に context `kanata` を非破壊追記
   - 既存の cluster / context / ユーザーはすべて温存
   - `current-context` は変更しない

VM 起動とコントロールプレーン（kube-apiserver, etcd, CoreDNS）の初期化が完了するまで 1〜2 分かかる。

起動状況を確認するには:

```bash
tail -f /tmp/kanata.log
```

## 3. kubectl から接続する

context が追記されたら次のコマンドで kanata クラスタを操作できる。

```bash
kubectl --context kanata get nodes
```

context を既定にしたい場合:

```bash
kubectl config use-context kanata
# 以降は --context kanata を省略可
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
kubectl --context kanata apply -f hello-kanata.yaml
kubectl --context kanata get pod hello-kanata -w
```

`Running` になったらログを確認する。

```bash
kubectl --context kanata logs hello-kanata
# hello from kanata
```

## 次のステップ

- [設定](./configuration.md) — self-host / 外部クラスタ参加の切り替え、ポート、サブネットなどの変更方法
- [ネットワーク](./networking.md) — ClusterIP / クラスタ DNS の仕組みとスコープ外事項
- [トラブルシュート](./troubleshooting.md) — ノードが Ready にならない場合など
