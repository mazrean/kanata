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

`brew install` が完了すると、kanata-netd と kanata は launchd に自動登録・起動される。手動で `launchctl` を実行する必要はない。

> 初回起動時、macOS がシステム権限 (vmnet フレームワーク) の許可を求める場合がある。
> システム環境設定 → プライバシーとセキュリティ で許可すること。

### self-host モードの自動セットアップ

デフォルト（`--control-plane on` / `--kubeconfig` 未指定）の self-host モードでは、kanata の初回起動時に次の処理が自動的に行われる。追加作業は不要。

| 処理 | 生成先 |
|---|---|
| PKI 一式の生成（冪等） | `~/.kanata/pki/` |
| admin kubeconfig の生成 | `~/.kanata/admin.kubeconfig` |
| `~/.kube/config` への context 追記（非破壊） | `~/.kube/config` |

VM 起動とコントロールプレーンの初期化が完了したら次のコマンドで操作できる。

```bash
kubectl --context kanata get nodes
```

インストールされるもの:

| パス | 内容 |
|---|---|
| `$(brew --prefix)/bin/kanata` | kanata 本体 |
| `$(brew --prefix)/bin/kanata-pod-shim` | Pod VM シムプロセス |
| `$(brew --prefix)/bin/kanata-netd` | ネットワークデーモン |
| `$(brew --prefix)/share/kanata/kernel/vmlinux` | Pod VM 用 Linux カーネル |
| `$(brew --prefix)/share/kanata/nat-kernel/vmlinux` | ゲートウェイ VM 用 NAT カーネル |
| `$(brew --prefix)/share/kanata/io.kanata.kanata.plist` | kanata launchd plist |
| `$(brew --prefix)/share/kanata/io.kanata.netd.plist` | kanata-netd launchd plist |

## ログの確認

```bash
tail -f /tmp/kanata.log        # kanata メインデーモン
tail -f /tmp/kanata-netd.log   # kanata-netd
```

## 起動状態の確認

launchd に登録されているかどうかを確認する。

```bash
# kanata
launchctl print gui/$(id -u)/io.kanata.kanata

# kanata-netd
launchctl print gui/$(id -u)/io.kanata.netd
```

## 停止・アンインストール

### アンインストール前の launchd 登録解除

`brew uninstall` はバイナリを削除するが launchd 登録は自動解除されない。アンインストール前に必ず以下を実行すること。

```bash
launchctl bootout gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.kanata.plist
launchctl bootout gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.netd.plist
```

### アンインストール

```bash
brew uninstall mazrean/tap/kanata
```

## 関連

- [はじめに](./getting-started.md) — インストール後の起動からサンプル Pod 確認まで
- [設定](./configuration.md) — kubeconfig パス、ポート、サブネット等の変更
