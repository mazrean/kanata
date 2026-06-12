# ADR-0002 — vminitd initfs は公開 OCI イメージから生成する

- Status: Accepted
- Date: 2026-06-12
- Deciders: mazrean

## Context

kanata の Pod VM は起動時に vminitd(ゲスト内コントロールプレーン)を含む initfs(ext4 イメージ)を必要とする。initfs の生成には二つの手段がある:

1. **Static Linux SDK でクロスコンパイル**: apple/containerization のソースから linux/arm64 向けに自前ビルドする
2. **公開 OCI イメージを利用**: Apple が `ghcr.io/apple/containerization/vminit` に公開しているイメージから `InitImage.initBlock(at:for:)` で initfs 化する

API 調査(docs/spikes/00-api-survey.md §1.2)で、`ghcr.io/apple/containerization/vminit:0.33.4`(linux/arm64)が公開済みであることを確認した。

## Decision

**vminitd initfs は公開 OCI イメージから生成する**(`InitImage.initBlock(at:for:) -> Mount` を使用)。

- Static Linux SDK のセットアップ(~数 GB のダウンロード・クロスツールチェーン設定)を開発者に要求しない
- **vminit OCI イメージのタグは containerization パッケージバージョンと一致させる規約とする**(vminitd の gRPC API がパッケージと結合しているため、バージョンズレは起動失敗を招く)
- 現時点のピン: `vminit:0.33.4` = containerization `0.33.4`

## Consequences

- containerization バージョンを上げる際は vminit イメージタグも同時に更新する必要がある
- OCI レジストリ(`ghcr.io`)への疎通が `make bootstrap` 時に必要となる
- Apple がイメージを削除・非公開化した場合は手段 1(クロスコンパイル)へ切り替える
