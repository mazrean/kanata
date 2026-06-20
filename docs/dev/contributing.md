# コントリビューションガイド

## ADR の運用

アーキテクチャ上の重要な意思決定は ADR (Architecture Decision Record) として `docs/adr/` に記録する。

### ADR の書き方

テンプレート: `docs/adr/template.md`

```markdown
# ADR-NNNN — タイトル

- Status: Draft / Accepted / Deprecated / Superseded by ADR-XXXX
- Date: YYYY-MM-DD
- Deciders: (担当者・承認者)

## Context

意思決定の背景・制約・問題設定。

## Decision

採択した内容とその根拠。

## Consequences

採択により生まれる効果・トレードオフ・今後の制約。
```

### 番号付けと採択フロー

1. 番号は既存 ADR の連番で付ける(例: 現在最大が `0016` なら次は `0017`)
2. 新規作成時の Status は `Draft`
3. 実装・スパイク検証・レビューを経て `Accepted` に更新する
4. 既存の決定を覆す場合は古い ADR を `Superseded by ADR-XXXX` に更新し、新 ADR を作成する
5. ファイル名: `NNNN-<kebab-case-title>.md`

---

## スパイク・実験コードの規約

ADR-0007 に基づく。

### コード配置

- スパイク実行可能ターゲットは `Sources/spikes/<name>/` 配下に置く
- スパイク間で共有するユーティリティは `Sources/spikes/SpikeSupport/` にまとめ、各ターゲットが依存する
- `Package.swift` のターゲット名は `spike-s<N>-<slug>` の形式にする(例: `spike-s3-exec-server`)
- スパイクコードは対応 ADR が Accepted になった後に削除する。削除 PR には対応する ADR 番号を明記する
- `SpikeSupport` は本番コードに依存させない(本番コード → スパイクの逆依存を禁止)

### スパイクレポートの形式

スパイク結果は `docs/spikes/NN-<name>.md` に記録する。必須セクション:

1. **GO / NO-GO 判定** — 成立条件を満たしたか否かと理由
2. **計測値** — boot 時間・RTT・メモリフットプリントなど定量データ
3. **再現手順** — `make spike-sN` から結果確認までのコマンド列
4. **未解決事項** — 判明した新たな未知数と次のスパイク番号または M フェーズへの参照

結果表に書いてよいのは「実行した事実」のみ。実行していない項目に PASS を付けない。推定・論理的判断・「おそらく動く」などの表現は「未検証」と明示する。

### Makefile ターゲット

各スパイクは `make spike-s<N>` で実行できるターゲットを持つ。exit code で GO(0)/NO-GO(非 0) を表現する。

---

## ブランチ・コミット規約

### ブランチ命名

git log を見ると、マイルストーン単位でブランチが切られている:

```
m18-coredns-staticpod
```

形式: `m<N>-<kebab-case-description>`

### コミットメッセージ

実際の git log の慣習:

```
M18: CoreDNS を GatewayVM 内コンテナから static pod へ移設 (ADR-0016)
M17: CP static pod manifest を Resource Bundle 埋め込み — 起動時デフォルト materialize
M16: Homebrew 配布 (ADR-0015) — tap formula + release CI + バージョン機構
M15: コンテナイメージ内ツール(sh/curl/nc/printf)依存の剥離 — kanata-probe 静的バイナリ注入
```

- 先頭に `M<N>:` でマイルストーン番号を付ける
- 何をしたかを簡潔に日本語で記述する
- 関連 ADR がある場合は末尾に `(ADR-XXXX)` を付ける
- `—` で補足説明を加えることができる
- バグ修正は `fix(<scope>):` の形式も使われている

---

## ツールチェーン注意点

### Xcode / CLT

基準は Xcode 26 (Swift 6.3)。CLT 26.5 でも動くが、`swift test` 実行時に Testing.framework のパスを明示する必要がある。Makefile の `test` ターゲットが `DEVELOPER_DIR` の設定を見て自動的に対処するため、直接 `swift test` を実行するより `make test` を使うほうが確実。

複数の Xcode バージョンが共存する環境では `xcode-select` で明示的に指定する:

```bash
sudo xcode-select -s /Applications/Xcode26.app
```

### mise

`kind` / `kubectl` / `protoc` のバージョンは `.mise.toml` で固定されている。`make bootstrap` (内部で `mise install`) を実行すれば `.mise.toml` に記載のバージョンが自動的にインストールされる。

| ツール | バージョン |
|---|---|
| kind | 0.32.0 |
| kubectl | 1.36.1 |
| protoc | 31.0 |

### コード署名

VM エンタイトルメントが必要なバイナリは `kanata` と `spike-m23-vmnet-census` のみ (`Makefile` の `VM_BINARIES` 変数で管理)。`make build` が自動的に `make sign` を呼び出すため、通常は意識しなくてよい。署名設定: `signing/vm.entitlements`

### リリース CI

タグ駆動のリリースワークフロー(`.github/workflows/release.yml`)は **self-hosted macOS 26 ARM64 + Docker Desktop** のランナーが必要。GitHub-hosted runner では macOS 26 / Docker が使えないため動作しない。

---

## 関連ドキュメント

- [ビルドとテスト](./build-and-test.md)
- [アーキテクチャ](./architecture.md)
- [モジュール地図](./modules.md)
- ADR 一覧: `docs/adr/`
