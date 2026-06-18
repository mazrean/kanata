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

## launchd による登録・起動

### kanata-netd の登録

kanata-netd は vmnet フレームワークを管理するデーモンで、`sudo` が必要。

```bash
sudo launchctl bootstrap gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.netd.plist
```

### kanata の登録

```bash
launchctl bootstrap gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.kanata.plist
```

デフォルト設定では `~/.kube/config` の current-context でクラスタに接続する。

> 初回起動時、macOS がシステム権限 (vmnet フレームワーク) の許可を求める場合がある。
> システム環境設定でプライバシーとセキュリティを確認して許可すること。

## ログの確認

```bash
tail -f /tmp/kanata.log        # kanata メインデーモン
tail -f /tmp/kanata-netd.log   # kanata-netd
```

## 起動状態の確認

launchd に登録されているかどうかを確認する。

```bash
# kanata-netd
sudo launchctl print gui/$(id -u)/io.kanata.netd

# kanata
launchctl print gui/$(id -u)/io.kanata.kanata
```

## 停止・削除

### kanata の停止・削除

```bash
launchctl bootout gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.kanata.plist
```

### kanata-netd の停止・削除

```bash
sudo launchctl bootout gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.netd.plist
```

### アンインストール

```bash
brew uninstall mazrean/tap/kanata
```

## 関連

- [はじめに](./getting-started.md) — インストール後の起動からサンプル Pod 確認まで
- [設定](./configuration.md) — kubeconfig パス、ポート、サブネット等の変更
