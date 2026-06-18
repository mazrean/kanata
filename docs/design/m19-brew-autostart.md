# M19 設計: brew install 完結アーキテクチャ

- 作成日: 2026-06-18
- 作成者: architect
- 対象マイルストーン: M19
- ステータス: 確定

---

## 1. 目標

```
brew tap mazrean/tap
brew install mazrean/tap/kanata
```

この 2 コマンドだけで、launchd 登録・起動まで完結する。ユーザーは `launchctl` を手動で叩かない。

---

## 2. 前提の整理とドキュメントバグの指摘

### 2.1 sudo 不要の根拠

`kanata-netd` が vmnet フレームワークを操作できるのは `com.apple.security.virtualization` entitlement を持つからであり、root 権限は不要。

- `signing/vm.entitlements` に当該 entitlement が記述されている。
- `Makefile` の `kanata-install` / `netd-install` は両方とも `launchctl bootstrap gui/$(id -u)` を使用しており、`sudo` は一切ない。
- netd も gui domain ユーザーエージェントとして動作する。gui domain の Mach service 接続が io.kanata.netd で行われるため、kanata と同一 domain に置く必要がある。

### 2.2 ドキュメントバグ

以下ファイルの「`sudo` 必須」記述はアーキテクチャ上の制約ではなく**誤り**。ドキュメント担当(Task #4)が修正する。

| ファイル | 誤記箇所 |
|---|---|
| `docs/adr/0015-homebrew-release-distribution.md` §6 | `sudo launchctl bootstrap gui/$(id -u)` |
| `docs/user/installation.md` | 同上 |

正しくは:

```bash
launchctl bootstrap gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.netd.plist
```

---

## 3. post_install での自動登録: 実行順序と Ruby コード断片

### 3.1 実行順序

```
install ブロック(sandbox 外で実行)
  1. バイナリを bin/ に配置
  2. share/kanata/ にカーネル・plist・entitlements を配置
  3. codesign で 3 バイナリに vm.entitlements を再署名 ← 先に完了させる

post_install ブロック(sandbox の扱いは §6 参照)
  4. var/kanata/artifacts, var/kanata/run を mkpath
  5. launchctl bootout gui/<uid> io.kanata.netd.plist  (|| true で握り潰す)
  6. launchctl bootstrap gui/<uid> io.kanata.netd.plist
  7. launchctl bootout gui/<uid> io.kanata.kanata.plist (|| true で握り潰す)
  8. launchctl bootstrap gui/<uid> io.kanata.kanata.plist
```

netd を先に登録する理由: kanata の起動に `io.kanata.netd` Mach service が必要なため。

### 3.2 Ruby コード断片

実装担当(Task #2)がこの断片を `Formula/kanata.rb` の `post_install` に組み込む。

```ruby
def post_install
  # 作業ディレクトリを作成
  (var/"kanata/artifacts").mkpath
  (var/"kanata/run").mkpath

  uid = `id -u`.strip

  # netd を登録(冪等: 先に bootout して衝突を防ぐ)
  netd_plist = (share/"kanata/io.kanata.netd.plist").to_s
  quiet_system "launchctl", "bootout", "gui/#{uid}", netd_plist  # 未登録時の失敗を握り潰す
  system "launchctl", "bootstrap", "gui/#{uid}", netd_plist

  # kanata を登録(同上)
  kanata_plist = (share/"kanata/io.kanata.kanata.plist").to_s
  quiet_system "launchctl", "bootout", "gui/#{uid}", kanata_plist  # 未登録時の失敗を握り潰す
  system "launchctl", "bootstrap", "gui/#{uid}", kanata_plist
end
```

`quiet_system` は非 0 終了でも stderr 出力を抑制し abort しない。`bootout` の失敗(サービス未登録時)を静かに無視する意図に合致する。`bootstrap` 側は失敗を明示するため `system` のままとする。ただし §6 の sandbox リスクにより、呼び出しが `Operation not permitted` で失敗する可能性がある。その場合は §7 のフォールバックに切り替える。

---

## 4. 冪等性

Homebrew は `brew upgrade` のたびに `post_install` を実行する。再登録で衝突しないよう、各サービスを **bootout → bootstrap** の順で登録する。

- `bootout` が失敗(サービス未登録)しても無視する。
- `bootstrap` は plist の `Label` が既に登録済みの場合 `Operation not permitted` を返す。これを防ぐために bootout が必須。

この設計は `Makefile` の `kanata-install` / `netd-install` と同じパターン:

```makefile
@launchctl bootout gui/$$(id -u) $(KANATA_PLIST) 2>/dev/null || true
@launchctl bootstrap gui/$$(id -u) $(KANATA_PLIST)
```

---

## 5. uninstall 時の残留問題と対処方針

### 5.1 問題

`brew uninstall` はバイナリと `share/kanata/` を削除するが、LaunchAgent の登録は残る。`KeepAlive: true` のため、launchd はバイナリが消えた後も起動を試み続けてエラーを繰り返す。

### 5.2 Homebrew API の制約

Homebrew の安定 formula API に **uninstall フック**は存在しない。`def uninstall` は DSL に定義されていない。Cask には `uninstall` ディレクティブがあるが Formula にはない。

### 5.3 採用する対処方針: caveats 案内のみ

**`service` ブロックは採用しない**。理由は §6.2 で詳述する。

uninstall 前の停止手段は caveats による手動 `launchctl bootout` 案内のみとする。

#### caveats で手動 bootout 手順を案内

```
アンインストール前に launchd 登録を解除してください:
  launchctl bootout gui/$(id -u) \
    $(brew --prefix)/share/kanata/io.kanata.kanata.plist
  launchctl bootout gui/$(id -u) \
    $(brew --prefix)/share/kanata/io.kanata.netd.plist

その後:
  brew uninstall mazrean/tap/kanata
```

#### Makefile との整合

`Makefile` の `kanata-uninstall` / `netd-uninstall` は開発者用であり、Homebrew ユーザーとは経路が分かれる。両者は独立して動作する。

**なぜ `brew services stop` では停止できないか**: `service do` DSL が生成する launchd label は `homebrew.mxcl.kanata` であり、`post_install` が登録するジョブ `io.kanata.kanata` とは**別のジョブ**になる。`brew services stop` は `homebrew.mxcl.kanata` を操作するだけで `io.kanata.kanata` には届かない。

---

## 6. Homebrew `service do` DSL / `brew services` との関係

### 6.1 なぜ `post_install` で直接 launchctl を呼ぶか

`brew services start kanata` は `brew install` とは別コマンドである。M19 の要件「`brew install` 単独で完結」を満たすには `post_install` での直接登録が唯一の手段。

`service` ブロックのみを定義してユーザーに `brew services start` を求める方式は要件を満たさない。

### 6.2 `service` ブロックを**採用しない**

`service do` DSL が生成する launchd label は `homebrew.mxcl.kanata` であり、`post_install` が登録するジョブ `io.kanata.kanata` とは**完全に別のジョブ**になる。これにより以下の問題が生じる:

- `brew services start kanata` を実行すると `homebrew.mxcl.kanata` が**別プロセスとして二重起動**する。両ジョブとも `KeepAlive: true` のため、vmnet / VM リソースが競合し動作が壊れる。
- `brew services stop kanata` は `homebrew.mxcl.kanata` を止めるだけで `io.kanata.kanata` は停止しない。アンインストール前停止の導線として機能しない。

以上より `service` ブロックは Formula に含めない。`brew services` とは完全に無関係に動作する設計とする。

---

## 7. post_install と sandbox: リスク評価とフォールバック

### 7.1 リスク

Homebrew の `install` フェーズは `sandbox-exec` 下で実行される。`post_install` が同じ sandbox profile 下で動作するかどうかについて、公式ドキュメントに明示的な記述はない。

既知の事実:
- `test` ブロック内で `launchctl bootstrap gui/...` を呼ぶと `Operation not permitted` になる(Issue #5393)。
- Homebrew の sandbox profile は `launchctl` の service bootstrap サブコマンドを許可しない可能性がある。
- `SUPPORTED_NETWORK_ACCESS_PHASES = [:build, :test, :postinstall]` という定数が存在し、postinstall が区別されているが、sandbox の有効/無効とは別の制御。

### 7.2 QA が実機で確認すること

**QA が実機で要検証**:

```bash
brew reinstall mazrean/tap/kanata
# → post_install での launchctl が成功するか確認
# → 成功: 自動登録が機能する
# → 失敗(Operation not permitted): §7.3 のフォールバックを採用
```

### 7.3 フォールバック: caveats 案内への切り替え

`post_install` での launchctl が sandbox に阻まれる場合は、`post_install` から launchctl 呼び出しを削除し、caveats に手順を案内するだけとする。この場合、ユーザー体験は現状の「手動登録」から変わらない。

```ruby
def caveats
  <<~EOS
    launchd に登録して起動するには:
      launchctl bootstrap gui/$(id -u) \\
        #{opt_share}/kanata/io.kanata.netd.plist
      launchctl bootstrap gui/$(id -u) \\
        #{opt_share}/kanata/io.kanata.kanata.plist
  EOS
end
```

---

## 8. 実装担当への指示

| タスク | 担当 | 参照 |
|---|---|---|
| `Formula/kanata.rb` に §3.2 の `post_install` を実装。`service` ブロックを §6.2 に従い追加。| Task #2 | §3, §6 |
| `Makefile` の `kanata-uninstall` / `netd-uninstall` との整合確認 | Task #3 | §5 |
| `docs/adr/0015` §6, `docs/user/installation.md` の sudo 誤記修正 | Task #4 | §2.2 |
| `brew reinstall` で post_install launchctl が成功するか実機確認。`brew services` との二重登録衝突チェック | Task #5 | §6.2, §7.2 |

---

## 9. 設計判断の要約

1. **post_install で直接 launchctl**: `brew install` 単独完結の唯一の手段。
2. **bootout → bootstrap の順**: 冪等性を保証。Makefile と同じパターン。
3. **netd 先登録**: kanata が Mach service に依存するため。
4. **sudo 不要**: entitlement 署名により root 不要。既存ドキュメントの sudo 記述はバグ。
5. **service ブロックは不採用**: `service do` DSL の label `homebrew.mxcl.kanata` は `io.kanata.kanata` とは別ジョブになり、`brew services start` で二重起動・`brew services stop` で停止不能という二重の footgun が発生する。uninstall 前停止は caveats の `launchctl bootout` 案内のみとする。
6. **sandbox 不確定**: post_install で launchctl が blocked になるリスクあり。QA 実機確認後にフォールバックを選択。
