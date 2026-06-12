# 02 — S2 スパイク: ゲートウェイ VM ルーティング検証

- 対象: containerization 0.33.4 / VmnetNetwork + LinuxPod 3 VM 構成
- 実装: `Sources/spikes/spike-s2-gateway/`
- 実行日: 2026-06-12
- 状態: **実行完了 (X2 カーネルビルド + Test A/B PASS 確認済み・ADR-0005 確定)**

## 検証目的 (存立リスク #1)

**vmnet がフォワード済みフレーム、および未登録 src IP のフレームを通すか** — 1 枚の
`VmnetNetwork` 上の複数 VM 間で、gateway VM が masquerade + DNAT を使って
ClusterIP VIP (`10.96.0.1`) を backend Pod IP に転送できるかを検証する。

## 実行方法

```bash
export DEVELOPER_DIR=/Library/Developer/CommandLineTools
rm -f .artifacts/rootfs/initfs-s2.img .artifacts/rootfs/s2-*.img

# 通常 (Test C まで):
make spike-s2

# Test D 実施 (target を netshoot に変更):
make spike-s2-testd
```

## 結果 (2026-06-12 最終実行)

### 総合判定

**GO — ADR-0005 確定: X2 採用 (NAT カーネル + masquerade)**

実行した事実:
1. **vmnet は未登録 src IP のフレームを通す** — D1/D2 tcpdump で実証 (S2 本体)
2. **vmnet は src IP チェックをしない** — 往路フレームは宛先に届く
3. **Test A (X2 NAT カーネル + masquerade): PASS** — `curl http://10.96.0.1` → nginx 200 OK
4. **Test B (masquerade なし): FAIL (想定通り)** — 非対称ルーティングで TCP が fail (exit=28 timeout)
5. D2 の知見: Pod VM のデフォルトルートを gateway に向ければ conntrack の un-DNAT による
   最終ホップ src=ClusterIP (未登録 IP) も client に届く

設計上の必須条件:
- **Pod VM のデフォルトルートは gateway 向きに設定する** —
  Pod VM が `10.96.0.1` (ClusterIP) への reply を送るとき、ルートがなければ
  vmnet ブリッジが代理 ARP に応答して reply が吸い込まれる。
  デフォルトルートを gateway に向けておけば ARP を出さずに gateway 宛に L2 フレームを送れる。

### 各テスト結果

| 検証項目 | 結果 | 根拠 |
|---|---|---|
| VmnetNetwork 192.168.107.0/24 | PASS | 実測 |
| L2 疎通 (ping, client↔gateway↔target) | PASS | 実測 |
| ip_forward=1 (sysctl) | PASS | 実測 |
| NAT (kata カーネル) | FAIL | カーネルモジュール欠如 |
| **Test A: curl 10.96.0.1 (X2 NAT カーネル + masquerade)** | **PASS** | 実測 2026-06-12 (nginx 200 OK) |
| **Test B: masquerade なし** | **FAIL (想定通り)** | 非対称ルーティング、exit=28 timeout |
| **D1: 未登録 src IP 直接送信 (往路)** | **PASS** | tcpdump: echo request が target に到達 |
| D1: 往復成立 (ping) | FAIL | ARP 問題: reply が vmnet ブリッジ宛に |
| **D2: src=ClusterVIP gateway→client (往路)** | **PASS** | tcpdump: echo request が client に到達 |
| D2: 往復成立 (ping) | FAIL | ARP 問題: client の reply が vmnet ブリッジ宛に |

## X2 カーネルビルド + Test A 実行結果 (2026-06-12)

### 概要

linux-6.18.5 + containerization `kernel/config-arm64` を Docker でビルドし、
gateway VM のカーネルを切り替えて Test A (masquerade あり) と Test B (masquerade なし) を実施。

### ビルド手順

```bash
make fetch-nat-kernel-source   # linux-6.18.5.tar.xz ダウンロード (sha256 検証済み)
make build-nat-kernel          # Docker ビルド → .artifacts/nat-kernel/vmlinux (28 MB)
make spike-s2-testa            # Test A 実行 (--gateway-kernel .artifacts/nat-kernel/vmlinux)
```

### Test A 結果

| 項目 | 値 |
|---|---|
| gateway カーネル | linux-6.18.5-kanata-nat (28 MB) |
| NAT ツール | `/usr/sbin/nft` (nftables) |
| nft add table ip nat | exit=0 (NF_NAT/NFT_NAT/NFT_MASQ 有効確認) |
| curl http://10.96.0.1 | **exit=0 — nginx 200 OK** |
| curl stdout 先頭 | `<!DOCTYPE html><html>...Welcome to nginx!...` |

nft ruleset (実際に投入されたルール):
```
table ip nat {
    chain prerouting {
        type nat hook prerouting priority filter; policy accept;
        ip daddr 10.96.0.1 tcp dport 80 dnat to 192.168.107.4:80
    }
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip daddr 192.168.107.4 masquerade
    }
}
```

### Test B 結果

masquerade ルール (postrouting) を `nft flush chain ip nat postrouting` で削除後、
再度 `curl http://10.96.0.1` を実行。

- 結果: **exit=28 (curl timeout 5s)** — 想定通りの失敗
- 理由: DNAT で target に届くが、target からの reply が gateway IP でなく直接 client に戻ろうとし
  非対称ルーティングで TCP 接続が完了しない

Test B の FAIL は masquerade の必要性を実証している。

## Test D 詳細: tcpdump による決定実験

### D1 結果: client eth0 に未登録 IP を追加して target に ping

**構成:** client: `ip addr add 10.200.0.9/32 dev eth0`, ping -I 10.200.0.9 target

**target tcpdump (`.artifacts/logs/s2-testd1-target.log`):**
```
01:24:37 client(26:5a...) → target(7e:39...): 10.200.0.9 > target: ICMP echo request
          ← 未登録 src IP のフレームが target に到達 (vmnet は src を検査しない)
01:24:37 target(7e:39...) → 1e:91:80:5c:f8:64: target > 10.200.0.9: ICMP echo reply
          ← reply の宛先 MAC が vmnet ブリッジ (1e:91:80:5c:f8:64) になっている
```

target が `10.200.0.9` への reply を送るとき、`10.200.0.9` は `192.168.107.0/24 scope link`
の外かつルートなし → ARP を送出 → vmnet ブリッジが代理応答 → reply がブリッジに吸い込まれる。

### D2 結果: gateway lo に ClusterVIP をバインドして client に ping (本番最終ホップの模擬)

**構成:** gateway: `ip addr add 10.96.0.1/32 dev lo`, ping -I 10.96.0.1 client

**client tcpdump (`.artifacts/logs/s2-testd2-client.log`):**
```
01:24:42 gateway(a6:35...) → client(26:5a...): 10.96.0.1 > client: ICMP echo request
          ← 未登録 src IP (ClusterVIP) のフレームが client に到達 ★
01:24:42 client(26:5a...)  → 1e:91:80:5c:f8:64: client > 10.96.0.1: ICMP echo reply
          ← reply の宛先 MAC が vmnet ブリッジになっている (client に 10.96.0.1 のルートなし)
```

**決定的証拠:** gateway から src=ClusterVIP (`10.96.0.1`) で送ったフレームは client に到達した。
vmnet は未登録 src IP のフレームを drop しない。

reply が届かなかった理由は、client に `10.96.0.1 via gateway` のルートがなかったため
ARP を送出し vmnet ブリッジに吸い込まれたから。

本番構成での reply フロー:
- target → gateway: src=target IP (登録済み), dst=gateway IP (登録済み) → ARP 問題なし
- gateway は conntrack の逆 DNAT + 逆 masquerade → src=ClusterIP (未登録), dst=client IP
- **この最終ホップを D2 が模擬して往路 PASS を確認した** — これが設計成立の根拠
- Pod VM のデフォルトルートが gateway を向いていれば client は reply を gateway 宛に L2 直送できる

### `1e:91:80:5c:f8:64` — vmnet ブリッジの MAC

全テストで一貫して出現する。`createInterface` で登録されていない IP 宛の ARP に
vmnet が代理応答するときに使う MAC アドレスと推定。reply がこの MAC 宛に送られると
vmnet の内部 (Mac ホスト側) に吸い込まれてゲスト VM には届かない。

**注意**: masquerade があっても conntrack の un-DNAT により最終ホップの src=ClusterIP は未登録のまま。
ただし D2 が実証したように vmnet は未登録 src IP フレームを drop しない。vmnet の ARP 代理応答問題は
「未登録 dst IP 宛」にのみ発生する — Pod VM のデフォルトルートを gateway に向けることで回避できる。

## 判明事項まとめ

### vmnet の動作モデル (確定)

- **src IP チェックなし**: 未登録 src IP のフレームも宛先に届く
- **dst IP 不明時 ARP 代理応答あり**: 未登録 dst IP への ARP に vmnet ブリッジが応答する
- **影響**: 未登録 IP 宛のフレームは vmnet 外のゲスト VM に届かず Mac 側に吸い込まれる
- **Pod VM のデフォルトルートを gateway に向ける必要がある** —
  未登録 dst IP 宛に ARP を送ると vmnet ブリッジが代理応答し reply が吸い込まれる。
  デフォルトルートが gateway 向きであれば ARP なしで L2 直送できる

### カーネル: CONFIG_NF_NAT 非搭載 (kata prebuilt カーネルの問題)

- `nft add table ip nat` → `Error: Could not process rule: Not supported`
- `iptables -t nat -j DNAT` → `Extension DNAT revision 0 not supported, missing kernel module?`

**team-lead 確認済み:** `containerization` upstream の `kernel/config-arm64` には
`CONFIG_NF_NAT=y` / `NFT_NAT=y` / `NFT_MASQ=y` が入っている。
kata prebuilt カーネルを使ったことが原因。X2 で解消できる。

### X2 後の Test A 成立の見込み (推定)

masquerade + DNAT が有効になれば:
1. client → `10.96.0.1:80` (ルート: via gateway)
2. gateway prerouting: DNAT `10.96.0.1:80` → `target:80`
3. gateway postrouting: masquerade (src = client IP → gateway IP)
4. target → gateway: src=target IP (登録済み), dst=gateway IP (登録済み) ✓
5. gateway がコネクショントラッキングで逆 DNAT + 逆 masquerade
6. client に返る: src=10.96.0.1, dst=client IP → vmnet が通す (D2 で往路確認済み) ✓

## 計測結果

| 項目 | 時間 |
|---|---|
| vminit pull | 0.7 ms (キャッシュ) |
| initfs 作成 | 566 ms |
| netshoot pull | 1419 ms (キャッシュ) |
| netshoot unpack × 3 | 2808 ms / 2776 ms / 2799 ms |
| VM ブート × 3 | 448 ms / 377 ms / 338 ms |

## ADR-0005: ClusterIP 実装方式 → 昇格済み

この草案は `docs/adr/0005-gateway-vm-networking.md` に昇格した。詳細はそちらを参照。

主要決定:
- X2 採用 (NAT カーネル + masquerade) — Test A PASS で確定
- gateway VM のみ linux-6.18.5-kanata-nat (自前ビルド)
- Pod VM のデフォルトルートを gateway に向けること (必須)

## 出典

- [VmnetNetwork.swift@0.33.4](https://github.com/apple/containerization/blob/0.33.4/Sources/ContainerizationExtras/VmnetNetwork.swift)
- [containerization kernel/config-arm64](https://github.com/apple/containerization/tree/0.33.4/images/kernel)
- tcpdump ログ:
  - `.artifacts/logs/s2-testd1-target.log` (D1: target 側)
  - `.artifacts/logs/s2-testd2-client.log` (D2: client 側)
  - `.artifacts/logs/s2-testc-gateway.log` (Test C: gateway 側)
- 計画書: `/Users/mazrean/.claude/plans/refactored-finding-rabbit.md` § S2
