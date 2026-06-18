# はじめに

macOS (Apple Silicon) ホストを Kubernetes ワーカーノードとして参加させるまでの最短手順。

## 前提条件

- macOS 26 (Tahoe) 以上、Apple Silicon (arm64)
- Kubernetes クラスタ 1.36 以上への接続情報 (kubeconfig)

> Kubernetes 1.36 以上が必要な理由は [ネットワーク](./networking.md) を参照。

## 1. インストール

```bash
brew tap mazrean/tap
brew install mazrean/tap/kanata
```

詳細は [インストール](./installation.md) を参照。

## 2. 起動を確認する

`brew install` が完了した時点で kanata-netd と kanata は launchd に自動登録・起動されている。手動での `launchctl` 実行は不要。

起動状態を確認するには:

```bash
launchctl print gui/$(id -u)/io.kanata.kanata
launchctl print gui/$(id -u)/io.kanata.netd
```

デフォルトでは `~/.kube/config` の current-context を使ってクラスタに接続する。
別の kubeconfig を使いたい場合は [設定](./configuration.md) を参照。

> 初回起動時、macOS がシステム権限 (vmnet フレームワーク) の許可を求める場合がある。
> システム環境設定 → プライバシーとセキュリティ で許可すること。

## 3. ノードが Ready になるのを確認

```bash
kubectl get nodes
```

kanata を起動したホストのノード名 (デフォルトはホスト名) が `Ready` になるまで待つ。
通常 30 秒程度かかる。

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
kubectl apply -f hello-kanata.yaml
kubectl get pod hello-kanata -w
```

`Running` になったらログを確認する。

```bash
kubectl logs hello-kanata
# hello from kanata
```

## 次のステップ

- [設定](./configuration.md) — kubeconfig、ポート、サブネットなどの変更方法
- [ネットワーク](./networking.md) — ClusterIP / クラスタ DNS の仕組みとスコープ外事項
- [トラブルシュート](./troubleshooting.md) — ノードが Ready にならない場合など
