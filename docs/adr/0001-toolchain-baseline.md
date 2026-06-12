# ADR-0001 — ツールチェーン基線: macOS 26 / Xcode 26 / Swift 6.2

- Status: Accepted
- Date: 2026-06-12
- Deciders: mazrean

## Context

kanata は `apple/containerization` フレームワーク(0.33.4)に依存する。API 調査(docs/spikes/00-api-survey.md §1.1)で以下が判明した:

- containerization は 0.2.0 以降の全タグで `swift-tools-version 6.2` を要求し、Swift 6.1 対応タグは存在しない
- vmnet 系 API(VmnetNetwork など)は `@available(macOS 26)` アノテーションが付く
- containerization の README は明示的に **macOS 26 + Xcode 26** を必要環境として記載している
- `.swift-version` ファイルは 6.3.0(vminitd クロスコンパイル向け)だが kanata 本体のビルドには Swift 6.2 以上が必要

mise によってプロジェクトローカルの非 Swift ツール(kind / kubectl / protoc)のバージョンを固定し、開発者間の差異を排除する。

## Decision

- **ビルド必須環境**: macOS 26 以上 + Xcode 26 以上(Apple Silicon)
  - **代替**: Xcode 26 アプリの代わりに **CLT 26.5**（Swift 6.3.2 + macOS 26 SDK）でもビルドおよびテスト実行が可能。`DEVELOPER_DIR=/Library/Developer/CommandLineTools` で切り替える。Makefile は `export DEVELOPER_DIR ?= /Library/Developer/CommandLineTools` でデフォルト設定済み
  - CLT と Xcode を共存させる場合、`sudo xcode-select -s /Library/Developer/CommandLineTools` は不要。`DEVELOPER_DIR` 環境変数で切り替えれば十分
- **Swift バージョン**: 6.2 以上(`swift-tools-version: 6.2`、`platforms: [.macOS("26.0")]`)
  - CLT 26.5 が提供する Swift 6.3.2 は 6.2+ を満たす
- **containerization**: `.exact("0.33.4")` でバージョンピン。experimental API のため minor バージョンアップでも破壊的変更が起こりうる
- **非 Swift ツール管理**: mise 経由(`.mise.toml` 参照)。kind 0.32.0 / kubectl 1.36.1 / protoc 31

## Consequences

- Xcode 26 アプリまたは CLT 26.5 のインストールが必要。CI も macOS 26 + CLT 26.5 ランナーで対応可能
- Swift 6.1 環境での `swift build` は失敗する(ツールチェーン要件未充足)
- swift-testing フレームワーク(`Testing.framework`)は CLT 26.5 では `/Library/Developer/CommandLineTools/Library/Developer/Frameworks/` に存在するが、実行時 rpath の設定が必要。`swift test` には `-Xswiftc -F... -Xlinker -rpath -Xlinker ...` フラグが必要(Makefile の `SWIFT_TESTING_FLAGS` 変数参照)
- containerization のバージョンアップは vminit OCI イメージタグの変更を伴うため意図的な作業として扱う(ADR-0002 参照)
