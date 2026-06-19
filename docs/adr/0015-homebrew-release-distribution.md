# ADR-0015 — Homebrew 配布アーキテクチャ

- Status: Superseded by [ADR-0021](./0021-multi-cluster.md)
- Date: 2026-06-18
- Deciders: mazrean

> **【ADR-0021 により廃止】**
> M19/M20 では `brew install` 完了時に `post_install` がシングルトンクラスタ用 launchd サービス
> (`io.kanata.kanata`, `io.kanata.netd`) を自動 bootstrap していた。
> ADR-0021 (マルチクラスタ対応) でこの自動起動は廃止される。
> `brew install` はバイナリ・カーネル・ライブラリの配置のみを行い、
> クラスタは `kanata create cluster <name>` で明示的に作成するようになった。
> plist の生成と launchd 登録もクラスタ作成時に per-cluster で行われる。
> 詳細は [ADR-0021](./0021-multi-cluster.md) を参照。

## Context

kanata は macOS 26 / Apple Silicon 専用の K8s ノードエージェントであり、以下の特性を持つ:

- vmnet フレームワーク使用のため root 権限(vmnet entitlement)が必要
- launchd ユーザーエージェントとして常駐する
- 署名必須(`signing/vm.entitlements` — `com.apple.security.virtualization`)
- ランタイム依存物が複数ある(標準 kernel, NAT kernel, gw OCI image, kanata-probe)

これらを `brew install` 1 コマンドで完結させることが目標。

### ランタイム依存物の整理

| 成果物 | ビルド方法 | サイズ目安 |
|---|---|---|
| kanata, kanata-pod-shim, kanata-netd | swift build + codesign | 数十 MB |
| 標準 kernel (vmlinux) | kata 3.17.0 tar.xz から抽出 | ~50 MB(抽出後) |
| NAT kernel (vmlinux) | linux-6.18.5 ソースから Docker ビルド | ~20–30 MB |
| gw OCI image (OCI layout ディレクトリ) | docker buildx + OCI tar | ~10–20 MB |
| kanata-probe | CGO_ENABLED=0 Go 静的バイナリ(ARM64 Linux) | < 5 MB |

## Decision

### 1. リリース tarball のレイアウトとアーカイブ名

アーカイブ名:

```
kanata-<version>-arm64-macos.tar.gz
```

例: `kanata-v0.1.0-arm64-macos.tar.gz`

tarball 内ディレクトリ構造:

```
kanata-<version>/
├── bin/
│   ├── kanata                  # 署名済み(vm.entitlements)
│   ├── kanata-pod-shim         # 署名済み(vm.entitlements)
│   └── kanata-netd             # 署名済み(vm.entitlements)
├── kernel/
│   └── vmlinux                 # 標準 kata kernel(tarball 同梱)
├── nat-kernel/
│   └── vmlinux                 # NAT kernel(CI ビルド、tarball 同梱)
├── gw-image/                   # OCI Layout ディレクトリ(そのまま同梱)
│   ├── index.json
│   ├── oci-layout
│   └── blobs/
│       └── sha256/
├── probe/
│   └── kanata-probe            # 静的 ARM64 Linux バイナリ
└── VERSION                     # バージョン文字列(例: v0.1.0)
```

**命名規約**:

- バージョンは `v<MAJOR>.<MINOR>.<PATCH>` (例: `v0.1.0`)
- アーカイブ名は常に `kanata-<version>-arm64-macos.tar.gz`
- GitHub Release アセット名と tarball 内トップディレクトリ名は `kanata-<version>` で一致させる

### 2. kernel 戦略

**標準 kernel(vmlinux, kata 3.17.0)**: **tarball 同梱**とする。

理由: Homebrew formula の `resource` ブロックは fetch + shasum 検証を行うが、~170 MB の tar.xz を `brew install` 時に毎回 DL させるとユーザー体験が悪い。CI で一度抽出した vmlinux(~50 MB 相当)を tarball に含める方がオフラインインストール・低速回線への配慮が大きい。また、kata 3.17.0 kernel は固定バージョンであり、GitHub Release アセット側で sha256 を管理すれば formula resource と実質同等のピンが実現できる。

**NAT kernel(linux-6.18.5 + LOCALVERSION=-kanata-nat)**: **tarball 同梱**とする。

理由: ソースから Docker ビルドが必要であり、ユーザー側でのビルドは現実的でない。CI の `build-nat-kernel` ターゲットでビルドした成果物を GitHub Release アセットに含める。

**GitHub Release アセット構成**:

```
kanata-v0.1.0-arm64-macos.tar.gz   # 全成果物同梱 tarball
kanata-v0.1.0-arm64-macos.tar.gz.sha256  # SHA-256 チェックサム
```

GitHub Release の単一アセットサイズ上限は 2 GB。tarball 総量(バイナリ ~60 MB + kernel 2 本 ~80 MB + gw image ~20 MB = ~160 MB 程度)は上限に収まる。

### 3. 署名戦略

**CI で ad-hoc codesign → tar.gz 経由で署名は失効 → formula install 時に再署名する**。

理由: macOS の ad-hoc 署名(codesign --sign -)は、ファイルシステム上の署名データ(code signature LC)をバイナリに埋め込む。tarball で転送・展開しても署名ビットは残るが、quarantine 属性が付いたファイルや Gatekeeper が絡む場合は再署名が実質必要になる。また、ad-hoc 署名はチーム ID/証明書を持たないため、他マシンで Gatekeeper の承認を得るには `xattr -dr com.apple.quarantine` が必要。Homebrew formula は `bottle` として配布する場合でも、entitlements を要するバイナリは formula の `def install` ブロックで `system "codesign", ...` を呼ぶのが確立された方法。

結論:
1. CI は `swift build -c release` → `codesign --force --sign - --entitlements signing/vm.entitlements` の順で全 VM バイナリに署名し tarball を作成する
2. formula の `install` ブロック末尾で `bin/kanata`, `bin/kanata-pod-shim`, `bin/kanata-netd` に対して再署名コマンドを実行する

```ruby
# Formula install ブロック末尾(実装担当への参考 — formula 実装は Brew メンバーが行う)
["kanata", "kanata-pod-shim", "kanata-netd"].each do |b|
  system "codesign", "--force", "--sign", "-",
         "--entitlements", "#{HOMEBREW_PREFIX}/share/kanata/vm.entitlements",
         bin/b
end
```

entitlements ファイル(`signing/vm.entitlements`)は tarball の `share/kanata/vm.entitlements` として同梱し、formula がインストール先に配置する。

### 4. Formula の置き場

**別 tap リポジトリ `mazrean/homebrew-tap`** とする。

理由:
- kanata は `brew install` の formula 審査を通す汎用ツールではなく、macOS 26 + Apple Silicon 専用の特殊ソフトウェアであるため、homebrew-core への収録は不適切
- tap 方式なら `brew tap mazrean/tap && brew install mazrean/tap/kanata` の 2 コマンドで完結し、ユーザー体験に大きな差はない
- tap リポジトリ内に `Formula/kanata.rb` 1 ファイルを置く構成

**tap 自動更新フロー**:

1. kubeapplet リポジトリの CI(release.yml)がタグプッシュをトリガーに tarball と sha256 を GitHub Release にアップロード
2. release.yml の最終ステップで `mazrean/homebrew-tap` リポジトリに対し `gh` CLI または REST API でプルリクエストを作成し、`Formula/kanata.rb` の `url` / `sha256` / `version` を新バージョンに書き換える
3. tap リポジトリのメンテナー(mazrean)が PR をマージ → ユーザーが `brew upgrade` で新バージョンを取得

### 5. バージョン採番

**git tag `v*` を唯一の正であり、ビルド時に Swift コードへ埋め込む**。

埋め込み経路:

```
git tag v0.1.0
  ↓
CI: git describe --tags --match 'v*' --abbrev=0
  → バージョン文字列(例: "v0.1.0")
  ↓
swift build -Xswiftc -DKANATA_VERSION=\"v0.1.0\"
  または
Sources/KanataVersion.swift に let kanataVersion = "v0.1.0" を生成
  ↓
kanata --version → "kanata v0.1.0"
```

実装方式の選択は QA メンバーが担当する。推奨は CI で `VERSION` ファイルを自動生成して `swift build` 時に読み込む方式(ビルドシステム依存が少ない)。

タグ形式: `v<MAJOR>.<MINOR>.<PATCH>`(例: `v0.1.0`)。pre-release は `v0.1.0-alpha.1` 等の semver 準拠。

### 6. Caveats

formula の `caveats` に必ず記載する内容:

```
kanata は macOS 26 / Apple Silicon 専用です。他の環境では動作しません。

起動前に kanata-netd を launchd に登録してください:
  sudo launchctl bootstrap gui/$(id -u) \
    $(brew --prefix)/share/kanata/io.kanata.netd.plist

kanata を launchd に登録して起動:
  launchctl bootstrap gui/$(id -u) \
    $(brew --prefix)/share/kanata/io.kanata.kanata.plist

vmnet フレームワーク(仮想ネットワーク)を使用します。
初回起動時に macOS がシステム権限の許可を求める場合があります。

ログの確認:
  tail -f /tmp/kanata.log
  tail -f /tmp/kanata-netd.log
```

> **【M19 訂正】** M19 で `post_install` による自動 launchd 登録を実装した。`brew install` 完了時点で kanata-netd・kanata は自動登録・起動される。ユーザーが手動で `launchctl bootstrap` を実行する必要はない。
>
> また、上記 caveats の `sudo launchctl` は誤り。`kanata-netd` は `com.apple.security.virtualization` entitlement を持ち gui domain ユーザーエージェントとして動作するため、`sudo` は不要。正しくは:
>
> ```bash
> launchctl bootstrap gui/$(id -u) \
>   $(brew --prefix)/share/kanata/io.kanata.netd.plist
> ```
>
> M19 以降は `post_install` が自動で上記を実行するため、caveats には手動手順の代わりにログ確認・状態確認・アンインストール前 bootout 手順を記載する。実際の文面は `docs/user/installation.md` および M19 設計ドキュメント (`docs/design/m19-brew-autostart.md`) を参照。

launchd plist は formula の `install` ブロックで生成し `$(brew --prefix)/share/kanata/` に配置する。`kanata-install` / `netd-install` Make ターゲットで行っている python3 生成ロジックを formula Ruby コードに移植する。

---

## 実装担当への指示

### CI メンバー(release.yml 担当)

**責務**: GitHub Actions workflow でタグ駆動リリースを実装する。

必須ステップ:
1. `on: push: tags: ['v*']` でトリガー
2. `git describe --tags --match 'v*' --abbrev=0` でバージョン取得 → 環境変数 `KANATA_VERSION` に格納
3. `swift build -c release` → `make sign`(VM_BINARIES に対して `codesign --force --sign - --entitlements signing/vm.entitlements`)
4. `make build-nat-kernel` (Docker 必須)
5. `make build-gw-image` (Docker 必須)
6. `make build-kanata-probe`
7. tarball 作成スクリプト(`scripts/bundle.sh`)を呼び出して `kanata-${KANATA_VERSION}-arm64-macos.tar.gz` を生成
8. `shasum -a 256 kanata-${KANATA_VERSION}-arm64-macos.tar.gz > kanata-${KANATA_VERSION}-arm64-macos.tar.gz.sha256`
9. `gh release create ${KANATA_VERSION} --title "kanata ${KANATA_VERSION}" kanata-${KANATA_VERSION}-arm64-macos.tar.gz kanata-${KANATA_VERSION}-arm64-macos.tar.gz.sha256`
10. sha256 値を読み取り、`mazrean/homebrew-tap` の `Formula/kanata.rb` を PR で更新

ランナー要件: macOS 26 + Apple Silicon (self-hosted) + Docker Desktop

**出力ファイルパス**:
- tarball: `kanata-${KANATA_VERSION}-arm64-macos.tar.gz`
- sha256: `kanata-${KANATA_VERSION}-arm64-macos.tar.gz.sha256`

### Pkg メンバー(bundle スクリプト + Makefile release ターゲット担当)

**責務**: tarball を組み立てるスクリプト `scripts/bundle.sh` と Makefile の `release` ターゲットを実装する。

`scripts/bundle.sh` の仕様:
- 引数: `$1` = バージョン文字列(例: `v0.1.0`)、`$2` = リリースビルドディレクトリ(例: `.build/arm64-apple-macosx/release`)
- 前提: 以下が生成済みであること
  - `$2/kanata`, `$2/kanata-pod-shim`, `$2/kanata-netd`(署名済み)
  - `.artifacts/kernel/vmlinux`
  - `.artifacts/nat-kernel/vmlinux`
  - `.artifacts/gw-image/`(OCI layout)
  - `.build/kanata-probe/kanata-probe`
  - `signing/vm.entitlements`
- 出力: `kanata-${VERSION}-arm64-macos.tar.gz`
- ディレクトリ構造はこの ADR §Decision-1 のレイアウトに従う
- `share/kanata/vm.entitlements` として `signing/vm.entitlements` を含める

Makefile の `release` ターゲット:

```makefile
release: build build-kanata-probe build-nat-kernel build-gw-image fetch-kernel
    @$(MAKE) sign RELEASE=1  # または release ビルドに対して sign
    @bash scripts/bundle.sh $(KANATA_VERSION) $(RELEASE_DIR)
```

`KANATA_VERSION` 変数は CI から渡す。ローカル実行時は `make release KANATA_VERSION=v0.1.0` で指定。

### Brew メンバー(Formula + tap 更新 workflow 担当)

**責務**: `mazrean/homebrew-tap` リポジトリに `Formula/kanata.rb` を実装し、tap 更新 workflow を整備する。

formula ファイルパス: `Formula/kanata.rb`

formula が行うべきこと:
1. `url` に `https://github.com/mazrean/kubeapplet/releases/download/<version>/kanata-<version>-arm64-macos.tar.gz` を指定
2. `sha256` を指定(CI が自動更新)
3. `bin/` 配下の 3 バイナリをインストール
4. `share/kanata/vm.entitlements` をインストール
5. launchd plist を生成して `share/kanata/` に配置(`kanata-install` / `netd-install` の python3 生成ロジックを Ruby に移植)
   - `--kernel-path`, `--nat-kernel-path`, `--shim-binary`, `--artifacts-dir`, `--run-dir`, `--pod-subnet 192.168.210.0`, `--netd-service io.kanata.netd`, `--kubelet-port 10250` を ProgramArguments に含める
   - 標準 kernel パス: `opt_share/"kanata/kernel/vmlinux"`
   - NAT kernel パス: `opt_share/"kanata/nat-kernel/vmlinux"`
   - shim バイナリパス: `opt_bin/"kanata-pod-shim"`
   - artifacts-dir: `var/"kanata/artifacts"` (または `~/.kanata/artifacts`)
   - run-dir: `var/"kanata/run"` (または `~/.kanata/run`)
6. kanata-netd plist: `--subnet 192.168.210.0 --mask 255.255.255.0` と MachServices `io.kanata.netd`
7. 3 バイナリに対して再署名: `system "codesign", "--force", "--sign", "-", "--entitlements", (share/"kanata/vm.entitlements").to_s, b`
8. `kernel/`, `nat-kernel/`, `gw-image/`, `probe/` を `share/kanata/` 以下に配置
9. caveats に §Decision-6 の内容を記載

tap 更新 workflow: `mazrean/homebrew-tap` 側に `.github/workflows/update-formula.yml` を置き、`repository_dispatch` または `workflow_dispatch` で kubeapplet の release.yml から呼び出す方式とする。

### QA メンバー(バージョン埋め込み + README + 統合担当)

**責務**: `kanata --version` にバージョン文字列を埋め込み、README を更新し、統合テストを行う。

バージョン埋め込みの推奨実装:
- `Sources/kanata/Version.swift`(または類似パス)に以下を生成する Makefile ターゲット `generate-version` を追加:

```makefile
generate-version:
    @echo 'let kanataVersion = "$(KANATA_VERSION)"' > Sources/kanata/Version.swift
```

- `swift build` より前に `generate-version` を呼び出す
- `kanata --version` サブコマンドまたは `ArgumentParser` の `.version` に `kanataVersion` を渡す

README に追記すべき内容:
- インストール方法: `brew tap mazrean/tap && brew install mazrean/tap/kanata`
- 前提条件: macOS 26 / Apple Silicon 限定
- launchd 起動手順
- ログ確認方法(`/tmp/kanata.log`, `/tmp/kanata-netd.log`)

---

## Consequences

- GitHub Release を唯一の配布物管理場所とし、formula は sha256 をピンするだけで整合性を担保できる
- tarball 同梱方式により、オフライン環境や低速回線でも `brew install` が完結する
- ad-hoc 再署名は formula install 時に行うため、追加のユーザー操作は不要
- NAT kernel ビルドに Docker が必要なため、CI ランナーは Docker 使用可能な self-hosted macOS 26 ARM64 マシンが必要
- Homebrew formula 審査を経ないため、homebrew-core への収録は行わない
