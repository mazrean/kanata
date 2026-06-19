# インストール

## 前提条件

| 項目 | 要件 |
|---|---|
| OS | macOS 26 (Tahoe) 以上 |
| アーキテクチャ | Apple Silicon (arm64) 必須。Intel Mac は非対応 |
| Kubernetes | 1.36 以上 |

## Homebrew によるインストール

mazrean/tap を追加して kanata をインストールする。

```bash
brew tap mazrean/tap
brew install mazrean/tap/kanata
```

> `brew install` 完了後、kanata は何も自動起動しない。クラスタは次のステップで明示的に作成する。

### インストールされるもの

| パス | 内容 |
|---|---|
| `$(brew --prefix)/bin/kanata` | kanata 本体 |
| `$(brew --prefix)/bin/kanata-pod-shim` | Pod VM シムプロセス |
| `$(brew --prefix)/bin/kanata-netd` | ネットワークデーモン |
| `$(brew --prefix)/share/kanata/kernel/vmlinux` | Pod VM 用 Linux カーネル |
| `$(brew --prefix)/share/kanata/nat-kernel/vmlinux` | ゲートウェイ VM 用 NAT カーネル |

## クイックスタート

### クラスタを作成する

```bash
kanata create cluster dev
```

クラスタ名には `[a-z0-9-]`（小文字英数字とハイフン、63 文字以内）が使える。`dev` / `staging` / `ci` など用途に応じて命名する。

`kanata create cluster` を実行すると次の処理が自動的に行われる。

| 処理 | 保存先 |
|---|---|
| サブネット・kubelet ポートの割り当て | `~/.kanata/clusters/<name>/cluster.json` |
| PKI 一式の生成 | `~/.kanata/clusters/<name>/pki/` |
| admin kubeconfig の生成 | `~/.kanata/clusters/<name>/admin.kubeconfig` |
| `~/.kube/config` への context 追記（非破壊） | `~/.kube/config` |
| launchd サービスの登録・起動 | `io.kanata.kanata.<name>`, `io.kanata.netd.<name>` |

> 初回起動時、macOS がシステム権限 (vmnet フレームワーク) の許可を求める場合がある。
> システム環境設定 → プライバシーとセキュリティ で許可すること。

### kubectl から接続する

VM 起動とコントロールプレーン（kube-apiserver, etcd, CoreDNS）の初期化が完了するまで 1〜2 分かかる。

```bash
kubectl --context kanata-dev get nodes
```

context 名は `kanata-<name>` の形式になる（例: `kanata-dev`）。

## クラスタの管理

### クラスタ一覧の表示

```bash
kanata get clusters
```

出力例:

```
NAME        STATUS    KUBELET-PORT  SUBNET           CONTEXT
dev         running   10250         192.168.100.0    kanata-dev
staging     running   10251         192.168.101.0    kanata-staging
```

### クラスタの削除

```bash
kanata delete cluster dev
```

削除すると launchd サービスの停止・`~/.kube/config` からの context 除去・状態ディレクトリの削除が自動的に行われる。

`--force` フラグで確認プロンプトをスキップできる。

### kubeconfig の再マージ

`~/.kube/config` を手動で編集した場合など、全クラスタの context を再追記したいときは:

```bash
kanata kubeconfig
```

特定クラスタの admin.kubeconfig を stdout に出力したい場合:

```bash
kanata kubeconfig dev
```

## ログの確認

```bash
tail -f /tmp/kanata-dev.log        # kanata メインデーモン (クラスタ名が dev の場合)
tail -f /tmp/kanata-netd-dev.log   # kanata-netd (クラスタ名が dev の場合)
```

## 起動状態の確認

launchd に登録されているかどうかを確認する。

```bash
# kanata (クラスタ名が dev の場合)
launchctl print gui/$(id -u)/io.kanata.kanata.dev

# kanata-netd (クラスタ名が dev の場合)
launchctl print gui/$(id -u)/io.kanata.netd.dev
```

## 停止・アンインストール

### クラスタを削除してからアンインストール

`brew uninstall` はバイナリを削除するが launchd 登録は自動解除されない。アンインストール前に全クラスタを削除すること。

```bash
# クラスタ一覧を確認
kanata get clusters

# クラスタを削除 (例: dev)
kanata delete cluster dev

# バイナリをアンインストール
brew uninstall mazrean/tap/kanata
```

---

## M19/M20 シングルクラスタからの移行

M19/M20 の `brew install` を使っていた場合、シングルトンのサービス (`io.kanata.kanata`, `io.kanata.netd`) が launchd に登録されたままになっている。次の手順で移行する。

> **注意**: M19/M20 の `post_install` が登録したシングルトンの plist は
> `~/Library/LaunchAgents/` に置かれている。`$(brew --prefix)/share/kanata/` ではない。

### 0. 旧 plist ファイルの場所を確認する

```bash
find ~/Library/LaunchAgents /Library/LaunchAgents \
  -name 'io.kanata.kanata.plist' -o -name 'io.kanata.netd.plist' 2>/dev/null
```

通常は以下のパスに存在する。

```
~/Library/LaunchAgents/io.kanata.kanata.plist
~/Library/LaunchAgents/io.kanata.netd.plist
```

### 1. 旧サービスを停止・登録解除する

```bash
# plist ファイルで bootout (推奨: 正確なラベルで停止できる)
launchctl bootout gui/$(id -u) ~/Library/LaunchAgents/io.kanata.kanata.plist
launchctl bootout gui/$(id -u) ~/Library/LaunchAgents/io.kanata.netd.plist

# plist ファイルがない場合はラベル指定でも停止できる
# launchctl bootout gui/$(id -u)/io.kanata.kanata
# launchctl bootout gui/$(id -u)/io.kanata.netd
```

サービスが登録されていない場合はエラーになるが無視してよい。

停止後、不要になった plist ファイルを削除する。

```bash
rm -f ~/Library/LaunchAgents/io.kanata.kanata.plist
rm -f ~/Library/LaunchAgents/io.kanata.netd.plist
```

### 2. kanata を最新版に更新する

```bash
brew upgrade mazrean/tap/kanata
```

### 3. 新しいクラスタを作成する

```bash
kanata create cluster dev
```

旧シングルトンの context 名は `kanata` だった。新しいクラスタの context 名は `kanata-<name>` 形式になるため、`kubectl --context kanata` ではなく `kubectl --context kanata-dev` を使う。

旧 context (`kanata`) は `~/.kube/config` に残ったままになる。不要であれば手動で削除する。

```bash
kubectl config delete-context kanata
kubectl config delete-cluster kanata
kubectl config delete-user kanata-admin
```

---

## 関連

- [はじめに](./getting-started.md) — インストール後の起動からサンプル Pod 確認まで
- [設定](./configuration.md) — kubeconfig パス、ポート、サブネット等の変更
