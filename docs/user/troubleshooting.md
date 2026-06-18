# kanata トラブルシューティング

よくある失敗パターンと対処法をまとめる。

---

## 起動しない

### kanata が即座に終了する

**症状**: `launchctl bootstrap` 後すぐにデーモンが落ちる。ログに `KubernetesClient init failed` が出る。

**原因と対処**:

1. kubeconfig が存在しないか、指定パスが間違っている。
   ```bash
   ls ~/.kube/config
   # ファイルが存在するか確認
   ```
   `--kubeconfig` フラグで明示的にパスを指定する。

2. `--bootstrap-mode on` 指定時に `--bootstrap-token` が未指定。
   ログに `bootstrap-mode=on requires --bootstrap-token` が出る。bootstrap token を生成して渡す。

### `[kanata-netd] vmnet_network_create 失敗` が出る

kanata-netd が vmnet ネットワークの作成に失敗している。

- kanata-netd が launchd に登録されているか確認する。`launchctl print gui/$(id -u)/io.kanata.netd` で状態を確認する。
- vmnet の操作には `com.apple.security.virtualization` entitlement が必要。`sudo` は不要。kanata-netd は gui ドメインユーザーエージェントとして動作する。
- 初回起動時に macOS のシステム権限許可プロンプトが表示された場合、システム環境設定 → プライバシーとセキュリティ で許可すること。

### kanata-netd が起動しているのに kanata が `netd subnet 未取得` とログに出る

kanata が起動時に kanata-netd へ 5 秒以内に接続できなかった。kanata は `--pod-subnet` の CLI 値を使って起動を続ける。

- 起動順序を確認する。kanata-netd が先に起動していること。
- `tail -f /tmp/kanata-netd.log` で kanata-netd が正常稼働しているか確認する。

---

## ノードが Ready にならない

### `kubectl get nodes` でノードが `NotReady` のまま

1. kanata のログを確認する。
   ```bash
   tail -f /tmp/kanata.log
   ```

2. kubeconfig の apiserver URL に到達できるか確認する。
   ```bash
   curl -k https://<apiserver-ip>:<port>/healthz
   ```

3. `--control-plane on`(デフォルト)の場合、CP static pod の起動を待っているか確認する。
   kube-apiserver / etcd / kube-controller-manager / kube-scheduler の 4 つの VM が起動するまで数分かかることがある。ログに `CP embedded manifests materialized` が出ていれば展開は完了している。

4. PKI ディレクトリが準備できているか確認する。
   ```bash
   ls ~/.kanata/pki/
   # ca.crt, apiserver.crt 等が存在するか
   ```
   PKI がない場合は `e2e/cp-bootstrap.sh` を実行して生成する。

### ノードが `Unknown` になる

kanata デーモンが Lease 更新を停止している(プロセスが落ちている)。`tail -f /tmp/kanata.log` でエラーを確認する。

---

## Pod が起動しない / Failed になる

### スコープ外の機能を指定した場合

以下の機能を指定すると Pod が `Failed` になり、Event が記録される(kanata の設計上の制限):

- `hostNetwork: true`
- `hostPID: true` / `hostIPC: true`
- `privileged: true`
- `capabilities` / `seccomp` / `SELinux` 指定
- `hostPath` ボリューム
- NetworkPolicy
- CSI ボリューム / device plugin

```bash
# イベントを確認してスコープ外の機能を特定する
kubectl describe pod <pod-name>
kubectl get events --field-selector involvedObject.name=<pod-name>
```

### GatewayVM が起動できずに ClusterIP が使えない

ログに `gateway VM boot failed — ClusterIP routing unavailable` が出ている場合、NAT カーネルイメージが存在しないか壊れている。

```bash
ls .artifacts/nat-kernel/vmlinux
# ファイルが存在するか確認

# 存在しない場合は再ビルド
make build-nat-kernel
```

### DNS が引けない

Pod VM 内から `<svc>.<ns>` の名前解決ができない場合:

1. CoreDNS static pod が起動しているか確認する。
   ```bash
   kubectl get pod -A | grep coredns
   ```

2. CoreDNS の設定ディレクトリが存在するか確認する。
   ```bash
   ls ~/.kanata/run/coredns/
   # Corefile と cluster.hosts が存在するか
   ```

3. CoreDNS は起動シーケンス中(kube-apiserver / etcd より後に起動する)は一時的に利用不可になる。通常 Pod は timeout/retry で自然回復する。

4. CoreDNS が扱えるのはクラスタ内ドメインのみ(外部名前解決は未対応)。`Corefile` には `forward` が意図的に含まれていない(ADR-0011)。外部 URL への curl 等は別途対処が必要。

---

## e2e・開発環境でのハマりポイント

### launchd の二重起動

**症状**: `launchctl bootstrap` でエラーが出る、または kanata が 2 プロセス起動している。

**原因**: 既に同じ plist でブートストラップ済みの状態でもう一度 bootstrap を実行した。

**対処**:
```bash
# まず bootout して登録を解除してから再登録する
launchctl bootout gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.kanata.plist
launchctl bootstrap gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.kanata.plist
```

### kindnet と kanata ノードの競合

**症状**: Docker Desktop がクラッシュする、kind クラスタのネットワークが壊れる。

**原因**: kind クラスタの `kindnet` CNI が kanata ノードの vmnet サブネットに干渉する。

**対処**: kanata ノードを含む e2e テストは Docker Desktop ではなく別ホストで実行することを推奨。kind クラスタのノードセレクタ等で kanata ノードに kindnet が侵入しないよう制御する。詳細は ADR-0005 を参照。

### e2e で kind kubelet が Pod を受け付けてしまう(偽 PASS)

**症状**: `kubectl get pods` で Pod が Running になっているが、実際には kanata 上で実行されていない。

**原因**: Pod に `nodeSelector: type: virtual-kubelet` または kanata ノードへの toleration が付いていないため、kind の kubelet が Pod をスケジュールしてしまっている。

**対処**: e2e テスト用 Pod には以下を必ず付与する。

```yaml
spec:
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
      effect: NoSchedule
```

### `--static-pod-path` と `--control-plane on` の競合

`--static-pod-path` を明示指定した場合、`--control-plane on`(デフォルト)であっても埋め込み CP manifest の展開はスキップされる。`--static-pod-path` が最高優先。意図通りの動作か確認すること。

---

## よくある質問

### kanata は Intel Mac で使えるか

使えない。Apple Silicon (arm64) 必須。Intel Mac は非対応。

### Kubernetes 1.35 以前のクラスタに接続できないか

接続できない。kanata の kubelet 実装は WebSocket(`v5.channel.k8s.io`)のみで SPDY/3.1 を実装しない。K8s 1.36+ が必要。

### Pod から外部インターネットに接続できるか

現時点では未対応(M8 エグレス課題 / ADR-0011)。CoreDNS の `forward` も省かれており、外部名前解決はできない。

### etcd のデータは永続化されるか

現在は永続化されない。kanata 再起動(または etcd static pod の再起動)でデータが消える。将来マイルストーンで対応予定。

---

## 関連ドキュメント

- [設定リファレンス](configuration.md) — 全 CLI フラグの一覧
- [運用ガイド](operations.md) — launchd 運用・ログ・デーモン再起動
- [ADR-0016 CoreDNS static pod 移設](../adr/0016-coredns-static-pod.md)
- [ADR-0014 static pod 機構とセルフホスト型 CP](../adr/0014-static-pods-and-self-hosted-control-plane.md)
