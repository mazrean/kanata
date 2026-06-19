# ADR-0017 — brew install だけで kubectl から触れる (PKI 自動生成 + kubeconfig 非破壊マージ)

- Status: Superseded by [ADR-0021](./0021-multi-cluster.md)
- Date: 2026-06-18
- Deciders: mazrean

> **【ADR-0021 により廃止】**
> M20 では kanata 初回起動時に PKI・admin kubeconfig を自動生成し、
> context 名 `kanata` を `~/.kube/config` に非破壊追記していた。
> ADR-0021 (マルチクラスタ対応) でシングルトンクラスタの自動生成は廃止される。
> context 名は per-cluster 形式 `kanata-<name>` になり（例: `kanata-dev`）、
> PKI・kubeconfig の生成は `kanata create cluster <name>` 実行時に行われる。
> 詳細は [ADR-0021](./0021-multi-cluster.md) を参照。

## Context

M19 で `brew install` から launchd 自動起動まで完結したが、実際に kubectl から
クラスタを操作できる状態にするための穴が残っていた（実機調査で確定）。

### 穴 1: `~/.kube/config` が存在しない → 即死

launchd plist の `ProgramArguments` は `--kubeconfig` を指定しない。
デフォルトは `~/.kube/config` だが、`brew install` 直後のクリーン環境ではこのファイルが存在しない。
結果、`KanataCommand.swift:163` の `KubeConfig.from(...)` が throw して kanata が即死する。

### 穴 2: PKI が存在しない → CP materialize が失敗

`controlPlane=on`（デフォルト）の CP materialize は `~/.kanata/pki` に証明書が存在する前提だが、
PKI を生成する手段は `e2e/cp-bootstrap.sh`（openssl, e2e 専用）しかなく、
本番経路（brew install → launchd 自動起動）には存在しなかった。

### 穴 3: kubectl context がユーザーに渡らない

PKI・admin kubeconfig が作られないため、`kubectl` で操作するための context が
`~/.kube/config` に追記されない。

## Decision

### 1. Swift ネイティブ PKI 生成

openssl への依存を排除し、PKI 一式の生成を Swift で実装する（担当 A）。
`apple/swift-certificates` + `swift-crypto`（RSA 2048 / SHA256）を使用。

kanata 起動時（self-host モード）に `PKIBootstrapper.ensurePKI(...)` を呼び、
`~/.kanata/pki` に必要な証明書・鍵を冪等生成する（両方ファイルが既存なら再生成しない）。

生成するファイル一覧は `e2e/cp-bootstrap.sh` と完全等価とする
（CN / O / SAN / extendedKeyUsage / basicConstraints / 有効期限 3650 日）。

### 2. admin kubeconfig の自動生成

`AdminKubeconfig.generate(...)` が `~/.kanata/pki` の `ca.crt` / `admin.crt` / `admin.key`
を base64 埋め込みした kubeconfig を `~/.kanata/admin.kubeconfig` に書き出す（担当 B）。

| 項目 | 値 |
|---|---|
| cluster 名 | `kanata` |
| context 名 | `kanata` |
| user 名 | `kanata-admin` |
| apiserver URL | `https://<podSubnet.2>:6443` |

本番 pod-subnet（`192.168.210.0`）では `https://192.168.210.2:6443`。

### 3. `~/.kube/config` への非破壊マージ

`KubeconfigMerger.mergeNonDestructive(...)` が `~/.kanata/admin.kubeconfig` の
cluster / user / context エントリを `~/.kube/config` に追記する（担当 B）。

- 既存の同名エントリは上書き（再インストール冪等）。それ以外は温存。
- `current-context` は変更しない（他のクラスタへの接続を壊さない）。
- `~/.kube/config` が存在しなければ新規作成（`~/.kube/` ディレクトリも作成）。
- パーミッション 0600、atomic write（一時ファイル + rename）。

### 4. self-host 判定

`controlPlane == "on"` かつ `--kubeconfig` がデフォルトのまま → **self-host モード**。
PKI / admin kubeconfig を生成し、kanata 自身も `~/.kanata/admin.kubeconfig` を使う。

`--kubeconfig` が明示指定された場合または `controlPlane == "off"` → **外部クラスタ参加モード**。
生成は一切せず既存挙動を維持する（M1〜M19 回帰防止）。
e2e スクリプト（`e2e-m13.sh` 等）は `--kubeconfig` を明示渡しするため、
必ず外部クラスタ参加モードに落ちる。

脆い判定を避けるため、`--kubeconfig` のデフォルト値はセンチネル定数
（`KanataCommand.defaultKubeconfigPath`）として一箇所に定義し実値比較で判定する。

### 5. 全体フロー（self-host モード）

```
kanata 起動 (controlPlane=on, self-host)
  └─ 1. PKIBootstrapper.ensurePKI(...)        → ~/.kanata/pki/* を冪等生成
  └─ 2. AdminKubeconfig.generate(...)          → ~/.kanata/admin.kubeconfig
  └─ 3. KubeconfigMerger.mergeNonDestructive   → ~/.kube/config に context "kanata" 追記
  └─ 4. kanata 自身の接続先を ~/.kanata/admin.kubeconfig に差し替え
  └─ 5. 既存の KubeConfig.from(...) 以降（CP materialize 等）はそのまま継続
```

上記 1〜4 は現在の `KubeConfig.from(...)`（`KanataCommand.swift:163`）より前に実行する。

## 検討した代替案

### 代替 A: `~/.kanata/` 専用ファイルのみ（~/.kube/config に追記しない）

`~/.kanata/admin.kubeconfig` にだけ書き、ユーザーが手動で
`kubectl --kubeconfig ~/.kanata/admin.kubeconfig` を指定する方式。

**却下理由**: brew install 後にユーザーが追加操作をしなければならず、
「brew install だけで kubectl から触れる」という M20 のゴールを達成できない。

### 代替 B: `current-context` を自動的に `kanata` へ切り替える

非破壊追記の後、`current-context` を `kanata` に書き換える。

**却下理由**: 他のクラスタを既定として使用しているユーザーの接続が意図せず切り替わる。
`brew install` という一般的な操作が副作用として kubectl の接続先を変更するのは驚きが大きい。
`kubectl --context kanata` で十分にユーザビリティを満たせる。

### 代替 C: openssl を Formula の depends_on で同梱

現行の `e2e/cp-bootstrap.sh` が使う openssl をそのまま Homebrew 依存に追加する。

**却下理由**:
- macOS 26 でも openssl は標準バンドルではないため実行環境依存が増える
- Formula でシェルスクリプトを呼び出す形は plist 経由の launchd 起動に混入できない
- Swift ネイティブ実装にすれば単体テストで証明書内容（CN / O / SAN / EKU）を直接検証できる

## Consequences

- `brew install mazrean/tap/kanata` の後、kanata 初回起動時に自動で
  `~/.kube/config` に context `kanata` が追記される。
  ユーザーは `kubectl --context kanata get nodes` だけで操作できる。
- `current-context` は変更されないため、既存クラスタへの接続は一切影響を受けない。
- 生成は冪等。kanata を再起動しても `~/.kanata/pki` / `~/.kube/config` の
  既存内容は保たれる（PKI を強制再生成したい場合は `~/.kanata/pki` を手動削除）。
- e2e スクリプトは `--kubeconfig` 明示渡しにより外部クラスタ参加モードに落ちるため
  M1〜M19 の既存テストは回帰しない。
- `apple/swift-certificates` / `swift-crypto` が新たな Package.swift 依存として加わる。
- launchd plist（`Formula/kanata.rb`）への変更は不要。
  `--control-plane` はデフォルト `on`、`--kubeconfig` は未指定のままで self-host モードが成立する。
- VM 起動とコントロールプレーン初期化が完了するまで 1〜2 分の待ち時間がある。
  context は kanata プロセス起動時（数秒以内）に追記されるが、
  `kubectl --context kanata get nodes` が成功するのは CP が Ready になってから。
