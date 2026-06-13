# ADR-0010 — attach: CRI ログ tail で stdout/stderr、stdin は非対応

- Status: Accepted
- Date: 2026-06-13
- Deciders: team-lead, vm-track

## Context

M5 で `kubectl attach` (HTTP upgrade → WebSocket v5.channel.k8s.io) を実装する際、
`vminitd` に **PID1 の stdin を後付けで再接続する API が存在しない** ことが
vm-track の調査で確認された。

vminitd が Pod 起動時に確立した stdin パイプを外部から差し替えたり、後から接続したりする
gRPC エンドポイントは実装されておらず、追加するにはゲスト側 vminitd の大幅な変更が必要になる。

## Decision

`/attach/{ns}/{pod}/{container}` WebSocket ハンドラを以下のように実装する。

- **stdout (ch1) / stderr (ch2)**: M4 で構築済みの CRI ログ tail 機能
  (`LogReader.streamWithStream(query:)`) を用いて、ログファイルを follow モードで読み続け、
  `CRILogEntry.stream` に従って `.stdout` エントリを ch1、`.stderr` エントリを ch2 に流す。
- **stdin (ch0)**: **非対応**。受信した ch0 フレームは無視する。
  `kubectl attach -i` でも接続自体は成立するが、入力は Pod プロセスに届かない。
- ステータスフレーム (ch3): 通常は返さない。ログ tail は follow=true で接続が続く限り流れ続け、
  クライアント切断または Pod 削除によって終了する。

## Consequences

- `kubectl attach` でコンテナの stdout/stderr リアルタイム出力を閲覧できる。
- `kubectl attach -i` (stdin) は接続は成立するが入力が届かない(サイレントに無視)。
  ユーザーがインタラクティブ操作を期待する場合は `kubectl exec -it` を使うこと。
- 将来 vminitd に stdin 再接続 API が追加された場合(M6 以降)、
  `AttachBridge.swift` の stdin drain 部分を gRPC 転送に差し替えることで対応できる。
- TTY リサイズ (ch4) は attach では機能しない(ログ tail に resize の概念がないため)。
