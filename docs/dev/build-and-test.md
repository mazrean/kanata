# ビルドとテスト

## 前提ツールチェーン

| 項目 | 要件 |
|---|---|
| OS | macOS 26 (Tahoe) 以上、Apple Silicon (arm64) 必須 |
| Xcode | Xcode 26 以上 (Swift 6.3 + macOS 26 SDK + Testing.framework) |
| CLT 代替 | CLT 26.5 (`export DEVELOPER_DIR=/Library/Developer/CommandLineTools`) |
| mise | kind 0.32.0 / kubectl 1.36.1 / protoc 31 を管理 |
| Docker | kind クラスタ用。NAT カーネルビルドにも必要 |

### Xcode と CLT のどちらを使うか

基準ツールチェーンは Xcode 26。CLT のみの環境でも `DEVELOPER_DIR` を指定すれば動くが、`swift test` に Testing.framework の検索パス追加が必要になる。Makefile の `test` ターゲットはこれを自動的に処理する。

```bash
# CLT 26.5 を使う場合(Xcode 未インストール環境向け)
export DEVELOPER_DIR=/Library/Developer/CommandLineTools
```

### ツールチェーン確認

```bash
make check-toolchain
```

arm64 / macOS 26 以上 / Swift 6.2 以上 / mise の 4 点を確認する。

---

## セットアップ手順

### 1. bootstrap

mise ツールのインストールと kata prebuilt カーネルのダウンロードを一括で行う。

```bash
make bootstrap
```

内部で `mise install` と `fetch-kernel` を実行する。kata カーネルのアーカイブ (~170 MB) をダウンロードし sha256 を検証してから `.artifacts/kernel/vmlinux` に配置する。

### 2. NAT カーネルのビルド(初回のみ、Docker 必要)

kata prebuilt カーネルは `CONFIG_NF_NAT` が無効のため、ゲートウェイ VM での DNAT/masquerade が動作しない。NAT 対応カーネル(linux-6.18.5)を別途ビルドする必要がある。

```bash
# ステップ1: ソースアーカイブのダウンロード(Docker 不要、約 150 MB)
make fetch-nat-kernel-source

# ステップ2: Docker でビルド(初回は ~10 分)
make build-nat-kernel
```

成果物: `.artifacts/nat-kernel/vmlinux`

Docker デーモンが起動していない場合はエラーになる。`fetch-nat-kernel-source` だけは Docker 不要なので、先にソースを取得しておくことができる。詳細は `docs/adr/0005-gateway-vm-networking.md` を参照。

### 3. ゲートウェイ VM コンテナイメージのビルド(初回のみ、Docker 必要)

M7 以降(ゲートウェイ VM / Service / CoreDNS)を使う場合は gw イメージも必要。

```bash
make build-gw-image
```

成果物: `.artifacts/gw-image/`(OCI Layout 形式)

### 4. kanata-probe のビルド(初回のみ)

M15 以降のプローブ機能を使う場合に必要。VM 内へ virtiofs 経由で注入される静的 ARM64 バイナリ。

```bash
make build-kanata-probe
```

成果物: `.build/kanata-probe/kanata-probe`

---

## ビルド

```bash
make build
```

`swift build` でデバッグビルドを行い、続けて VM 系バイナリへのコード署名を実行する。コード署名は Apple Virtualization フレームワークへのアクセスに必要な entitlements を付与する。

ビルド成果物は `.build/<arch>-apple-macosx/debug/` 以下に出力される。

コード署名だけを単独で行う場合:

```bash
make sign
```

---

## ユニットテスト

```bash
make test
```

`swift test` でテストを実行する。CLT 環境では `DEVELOPER_DIR` を設定した状態で実行すること(Makefile が Testing.framework の検索パスを自動補完する)。

---

## kind クラスタ

e2e テスト実行前に kind クラスタを起動する。

```bash
# 標準クラスタ(M1〜M9 e2e)
make kind-up

# 削除
make kind-down
```

M10 以降(CSR TLS / node identity)のテストは専用クラスタを使う:

```bash
# M10 専用クラスタ(kubelet-certificate-authority 有効)
make kind-up-m10

# 削除
make kind-down-m10
```

クラスタコンテキスト名: `kind-kanata-dev` (標準) / `kind-kanata-m10` (M10 系)

---

## e2e テスト

### 概要

`e2e/` ディレクトリには各マイルストーン対応の受け入れテストスクリプトが含まれる。

| スクリプト | 対象 | 必要なクラスタ |
|---|---|---|
| `e2e-m1.sh` | Node Ready/NotReady 遷移 | kind-kanata-dev |
| `e2e-m2.sh` | 単一コンテナ Pod 実行 + IP | kind-kanata-dev |
| `e2e-m3.sh` | init/マルチコンテナ/env/Volume/SA | kind-kanata-dev |
| `e2e-m4.sh` | kubectl logs | kind-kanata-dev |
| `e2e-m5.sh` | kubectl exec / exec -it | kind-kanata-dev |
| `e2e-m6.sh` | CrashLoop / probes / graceful | kind-kanata-dev |
| `e2e-m7.sh` | ClusterIP / CoreDNS / GatewayVM | kind-kanata-dev |
| `e2e-m8.sh` | image/rootfs GC + /metrics/resource | kind-kanata-dev |
| `e2e-m9.sh` | launchd 常駐化 + token 認可 | kind-kanata-dev |
| `e2e-m10.sh` | CSR TLS + SubjectAccessReview | kind-kanata-m10 |
| `e2e-m11.sh` | kubelet-csr-approver 自動承認 | kind-kanata-m10 |
| `e2e-m12.sh` | node identity 化 (bootstrap CSR) | kind-kanata-m10 |
| `e2e-m13.sh` | static pod + 自前コントロールプレーン | kind-kanata-m10 |
| `e2e-m15.sh` | distroless probe + resolv.conf 注入 | kind-kanata-m10 |
| `e2e-m18.sh` | CoreDNS static pod 移設 + DNS 解決 | kind-kanata-m10 |
| `e2e-regression-m12.sh` | M1〜M11 全 e2e 回帰 (node identity 構成) | kind-kanata-m10 |

補助スクリプト:

- `cp-bootstrap.sh` — PKI / kubeconfig 生成(M13 以降の CP 系 e2e で使用)
- `approve-csr.sh` — CSR 手動承認ループ(M10 で使用。M11 以降は kubelet-csr-approver が自動承認)

### 実行方法

各 e2e は `make` ターゲット経由で実行するのが推奨。前提チェックを Makefile が担う。

```bash
# 例: M1 e2e
make kind-up
make build
make e2e-m1

# 例: M7 e2e(NAT カーネル + GW イメージが必要)
make kind-up
make build
make build-nat-kernel   # Docker 必要
make build-gw-image     # Docker 必要
make e2e-m7

# 例: M12 e2e(CSR 対応クラスタが必要)
make kind-up-m10
make build
make build-nat-kernel
make e2e-m12
```

M10〜M18 は `kind-kanata-m10` クラスタ(kubelet-certificate-authority 有効)を使用する。

### M15 の追加前提

```bash
make build-kanata-probe          # kanata-probe 静的バイナリ
make build-probe-test-image      # distroless + static echo-server OCI イメージ
make e2e-m15
```

### e2e は実機必須

**e2e テストはすべて macOS 26 / Apple Silicon の実機でのみ動作する。** CI は現在 self-hosted ランナーを前提としており、GitHub-hosted runner では実行できない。kind クラスタ上で kanata Pod に `nodeSelector: type: virtual-kubelet` と適切な toleration を付与しないと、kind の kubelet が Pod を拾って偽 PASS になるため注意。

### 回帰テスト

node identity 構成(M12 以降)で M1〜M11 全 e2e をまとめて流す:

```bash
make kind-up-m10
make build
make build-nat-kernel
make build-gw-image
make e2e-regression-m12

# 特定マイルストーンのみ
make e2e-regression-m12 REGRESSION_TARGETS="m5 m9 m10 m11"
```

---

## クリーンアップ

```bash
# Swift ビルドキャッシュのみ
make clean

# ビルドキャッシュ + .artifacts/ 以下すべて
make distclean

# 生存 shim がいない場合に rootfs .img だけを削除
make gc-artifacts
```
