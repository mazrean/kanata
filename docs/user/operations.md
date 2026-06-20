# kanata 運用ガイド

kanata を macOS 上で継続稼働させるための運用手順。インストール後の日常操作・ログ確認・障害対応の基本をまとめる。

---

## launchd デーモン構成

クラスタごとに 1 つの launchd サービスが動作する。

| サービス名 | plist ファイル | 実行バイナリ | 役割 |
|---|---|---|---|
| `io.kanata.kanata.<name>` | `~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist` | `kanata` | vmnet ネットワーク管理・Pod VM 起動・kubelet エージェント本体 |

`kanata create cluster <name>` を実行すると plist が自動生成され launchd に登録・起動される。手動での `launchctl bootstrap` は不要。

手動で再登録する必要がある場合(例: plist のみ残っていて再起動したいとき)は以下を実行する。

```bash
launchctl bootstrap gui/$(id -u) \
  ~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist
```

### 停止

```bash
launchctl bootout gui/$(id -u) \
  ~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist
```

### 再起動

```bash
launchctl bootout gui/$(id -u) \
  ~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist
launchctl bootstrap gui/$(id -u) \
  ~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist
```

---

## ログ確認

クラスタごとにログファイルが分かれる。

| ファイル | 内容 |
|---|---|
| `/tmp/kanata-<name>.log` | クラスタ `<name>` の kanata ログ |

```bash
# リアルタイムで tail する (クラスタ名が dev の場合)
tail -f /tmp/kanata-dev.log
```

ログレベルは現在 `debug` 固定。kanata が標準出力(= ログファイル)に debug ログを書き出す。

---

## kanata の責務

| 責務 | 担当 |
|---|---|
| vmnet ネットワーク作成・所有 | kanata (インプロセス) |
| Pod VM へのネットワーク接続 | kanata (インプロセス) |
| Pod IP 払い出し | kanata |
| GatewayVM 起動・NAT・ClusterIP プロキシ | kanata |
| CoreDNS static pod 管理 | kanata |
| Node 登録 / Lease 更新 | kanata |
| Pod ライフサイクル管理 | kanata |

vmnet ネットワーク管理を含むすべての機能が `kanata` シングルバイナリ内で動作する。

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

kanata 再起動後、既存の実行中 Pod の状態は自動的に復元される。`PodRuntime` は起動時に実行中 Pod の VM 状態を再取得し、継続して管理する。

kanata を再起動すると vmnet ネットワークが一時中断されるため、既存 Pod VM のネットワーク接続は kanata の再起動完了まで一時的に失われる点に注意する。

---

## 関連ドキュメント

- [設定リファレンス](configuration.md) — 全 CLI フラグの一覧
- [トラブルシューティング](troubleshooting.md) — よくある失敗と FAQ
