# kanata 運用ガイド

kanata を macOS 上で継続稼働させるための運用手順。インストール後の日常操作・ログ確認・障害対応の基本をまとめる。

---

## launchd デーモン構成

kanata は 2 つの launchd デーモンから構成される。

| サービス名 | plist ファイル | 実行バイナリ | 役割 |
|---|---|---|---|
| `io.kanata.netd` | `$(brew --prefix)/share/kanata/io.kanata.netd.plist` | `kanata-netd` | vmnet ネットワーク所有プロセス。gui ドメインユーザーエージェントとして動作する |
| `io.kanata.kanata` | `$(brew --prefix)/share/kanata/io.kanata.kanata.plist` | `kanata` | kubelet エージェント本体 |

### 起動順序

**kanata-netd を先に起動すること。**

kanata 本体は起動時に `io.kanata.netd` Mach サービスへ接続し、vmnet サブネット情報を取得する(5 秒タイムアウト)。kanata-netd が起動していない場合、kanata は CLI の `--pod-subnet` 値をそのまま使って起動を続ける(best-effort)。

Homebrew でインストールした場合、`brew install` 完了時点で kanata-netd・kanata は自動登録・起動される。手動での `launchctl bootstrap` は不要。

手動で再登録する必要がある場合(例: アンインストール後の再登録)は以下を実行する。

```bash
# 1. kanata-netd を先に登録・起動
launchctl bootstrap gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.netd.plist

# 2. kanata 本体を登録・起動
launchctl bootstrap gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.kanata.plist
```

### 停止

```bash
# kanata を停止
launchctl bootout gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.kanata.plist

# kanata-netd を停止(kanata 停止後に行う)
launchctl bootout gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.netd.plist
```

### 再起動

```bash
# kanata のみ再起動(netd は継続)
launchctl bootout gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.kanata.plist
launchctl bootstrap gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.kanata.plist
```

---

## ログ確認

| ファイル | 内容 |
|---|---|
| `/tmp/kanata.log` | kanata メインデーモンのログ |
| `/tmp/kanata-netd.log` | kanata-netd のログ |

```bash
# リアルタイムで tail する
tail -f /tmp/kanata.log
tail -f /tmp/kanata-netd.log
```

ログレベルは現在 `debug` 固定。kanata と kanata-netd の両方が標準出力(= ログファイル)に debug ログを書き出す。

---

## netd と kanata の役割分担

| 責務 | 担当プロセス |
|---|---|
| vmnet ネットワーク作成・所有 | kanata-netd |
| vmnet blob を XPC 経由で配布 | kanata-netd |
| Pod VM へのネットワーク接続(vmnet blob 受け取り) | kanata-pod-shim(各 Pod) |
| Pod IP 払い出し | kanata 本体 |
| GatewayVM 起動・NAT・ClusterIP プロキシ | kanata 本体 |
| CoreDNS static pod 管理 | kanata 本体 |
| Node 登録 / Lease 更新 | kanata 本体 |
| Pod ライフサイクル管理 | kanata 本体 |

### なぜ kanata-netd を分けるのか

Apple の vmnet API は、vmnet ネットワークを所有するプロセスが生存し続けることを要求する。kanata 本体(shim プロセスの親)が終了すると vmnet ネットワークが破棄される。kanata-netd を独立プロセスとして分離することで、kanata 本体の再起動時も vmnet を維持できる(ADR-0008)。

---

## イメージ GC

OCI イメージキャッシュは `--artifacts-dir`(デフォルト: `.artifacts`)以下に格納される。

```
<artifacts-dir>/
  images/       # OCI イメージキャッシュ・rootfs イメージ
  kernel/       # Pod VM 用 Linux カーネル
  nat-kernel/   # GatewayVM 用 NAT カーネル
```

現時点では自動 GC 機能はない(M8 未実装)。不要なイメージを手動で削除する場合は `<artifacts-dir>/images/` 以下を操作する。操作は kanata 停止後に行うこと。

---

## デーモン再起動後の Pod 状態復元

kanata 再起動後、既存の実行中 Pod の状態は自動的に復元される。`PodRuntime` は起動時にシム(kanata-pod-shim)プロセスとのソケット接続を再確立し、Pod の状態を再取得する。

ただし以下の点に注意する:

- **kanata-netd は継続稼働させること**: kanata-netd を落とすと vmnet ネットワークが破棄され、既存の Pod VM のネットワーク接続が失われる。
- **kanata のみ再起動する場合**: 上記の「再起動」手順を参照。Pod VM の実行は shim プロセスが維持するため、kanata 再起動中も Pod は動作し続ける。

---

## 関連ドキュメント

- [設定リファレンス](configuration.md) — 全 CLI フラグの一覧
- [トラブルシューティング](troubleshooting.md) — よくある失敗と FAQ
