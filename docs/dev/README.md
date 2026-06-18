# 開発者向けドキュメント

kanata の内部設計・実装・開発フローについてまとめた開発者向けドキュメント。
ユーザー向けのインストール・設定は [`../user/`](../user/) を参照。

---

## 目次

| ドキュメント | 内容 |
|---|---|
| [architecture.md](architecture.md) | システム全体像。コンポーネント図・kubelet API データフロー・シムプロセス方式・static pod と自前 CP の設計概観 |
| [modules.md](modules.md) | `Sources/` 配下の全モジュールの責務地図。主要な型・依存関係を列挙 |
| [build-and-test.md](build-and-test.md) | ビルド・テスト・e2e 実行手順 |
| [contributing.md](contributing.md) | コントリビュートのガイドライン・コーディング規約・PR の出し方 |

---

## 設計記録

- [`../adr/`](../adr/) — アーキテクチャ決定記録 (ADR)。採択済みの設計判断はここに集約されている
- [`../spikes/`](../spikes/) — スパイク(実証実験)の記録。ADR の根拠となった実測データを含む

---

## 読む順序の目安

設計を把握したい場合は `architecture.md` → 個別モジュールは `modules.md` → 実際に動かしたい場合は `build-and-test.md` の順が自然。
重要な設計判断には各ドキュメントから該当 ADR への相対リンクを張っている。
