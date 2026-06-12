# ADR-0005 — ゲートウェイ VM ネットワーク: X2 採用 (NAT カーネル + masquerade)

- Status: Accepted
- Date: 2026-06-12
- Deciders: mazrean

## Context

Kubernetes の ClusterIP サービス (`10.96.0.0/16`) を Pod VM から到達可能にするには、
VIP を実 IP にマッピングする NAT が必要。`VmnetNetwork` 上の複数 VM 間で DNAT +
masquerade を動かす gateway VM 方式を S2 スパイク (`docs/spikes/02-gateway.md`) で検証した。

### vmnet の動作 (S2 で確定)

- **src IP チェックなし**: 未登録 src IP のフレームも宛先 VM に届く (D1/D2 で実証)
- **dst IP 不明時 ARP 代理応答あり**: 未登録 dst IP 宛の ARP に vmnet ブリッジが代理応答し、
  フレームが Mac 側に吸い込まれる — Pod VM のデフォルトルートを gateway に向けることで回避

### kata prebuilt カーネルの問題

kata prebuilt カーネル (vmlinux.container) には `CONFIG_NF_NAT` が無効のため、
`nft add table ip nat` が `Not supported` で失敗する。gateway VM にこのカーネルは使えない。

### 採用した代替案: X2 (vminit カーネル差し替え)

`containerization` upstream の `kernel/config-arm64` は `CONFIG_NF_NAT=y` / `NFT_NAT=y` /
`NFT_MASQ=y` を含む。linux-6.18.5 をこの config でビルドし gateway VM に使用することで
nftables DNAT + masquerade が動作する (Test A PASS で確定)。

## Decision

### カーネル選定

- **gateway VM**: `linux-6.18.5-kanata-nat` (containerization `kernel/config-arm64` ベース、自前ビルド)
- **Pod VM**: kata prebuilt カーネル (変更不要 — Pod VM 側に NAT 不要)

ビルド: `make fetch-nat-kernel-source && make build-nat-kernel`
成果物: `.artifacts/nat-kernel/vmlinux`

### nft ruleset (Test A で投入・動作確認済み)

```
table ip nat {
    chain prerouting {
        type nat hook prerouting priority filter; policy accept;
        ip daddr 10.96.0.1 tcp dport 80 dnat to <pod-ip>:80
    }
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip daddr <pod-ip> masquerade
    }
}
```

**masquerade は必須** — 無い場合、DNAT で Pod に届いても reply が非対称ルーティングで
戻らない (Test B: exit=28 timeout で実証)。

### 必須設計条件 (D2 由来)

**Pod VM のデフォルトルートを gateway に向けること。**

un-DNAT + 逆 masquerade 後の最終ホップでは src=ClusterIP (vmnet 未登録 IP) になるが、
D2 で「src=ClusterIP のフレームは client VM に到達する」ことを tcpdump で直接確認した。
reply が届かないのは client に ClusterIP へのルートがなく ARP が発生するため。
デフォルトルートが gateway を向いていれば ARP なしで L2 直送できる。

### 却下した代替案

- **X1 (Mac userspace NAT)**: X2 成立につき不要
- **X4 (L7 proxy)**: ClusterIP 仕様維持のため X2 を優先。X2/X1 双方失敗時のみ検討

## Consequences

- gateway VM にだけ自前ビルドカーネルが必要 — ビルド手順 (`make build-nat-kernel`) を
  開発セットアップに含める必要がある
- Pod VM のデフォルトルート設定が必須 — M1 の Pod VM 起動シーケンスで netconf に組み込む
- VmnetNetwork 1 枚につき gateway VM 1 台の構成 — ノード全体で 1 gateway か、
  Pod ネットワークごとに 1 gateway かは M1 で決定
- **フォールバック**: X2 が production で問題になった場合は X4 (L7 proxy) を検討

## 実証データ

S2 スパイク全テスト結果: `docs/spikes/02-gateway.md`

| 検証項目 | 結果 |
|---|---|
| Test A: curl 10.96.0.1 (X2 NAT カーネル + masquerade) | PASS (nginx 200 OK) |
| Test B: masquerade なし | FAIL (想定通り、exit=28 timeout) |
| D1: 未登録 src IP フレームが target に到達 (往路) | PASS |
| D2: src=ClusterVIP フレームが client に到達 (往路) | PASS |
