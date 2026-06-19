# M20 設計契約 — brew install だけで kubectl から触れる

> このドキュメントは M20 実装チーム（5 名）の**共有契約**。各担当はここで定義した
> インターフェース境界を厳守すること。型シグネチャ・パス・命名はこの文書が単一ソース。

## 背景 / 解決する穴

本番経路（`brew install` → launchd 自動起動）には次のギャップがある（実機調査で確定）:

1. launchd plist (`Formula/kanata.rb`) の `kanata` 起動引数は `--kubeconfig` 未指定 =
   デフォルト `~/.kube/config` を**読む**。本番ではこれが存在せず `KanataCommand.swift:163`
   の `KubeConfig.from(...)` が throw して即死する。
2. `controlPlane=on`（デフォルト）の CP materialize (`KanataCommand.swift:299`) は
   `~/.kanata/pki` に証明書が在る前提だが、本番経路に PKI 生成手段が無い。
   PKI/admin kubeconfig を作るのは `e2e/cp-bootstrap.sh`（openssl, e2e 専用）**だけ**。
3. 結果、kubectl から触る context もユーザーに渡らない。

## 決定（ユーザー承認済み）

- **非破壊マージ**: 生成した admin kubeconfig を `~/.kube/config` に追記する。
  既存の cluster/context/user は温存し、`current-context` は**変更しない**。
- **Swift ネイティブ移植**: openssl 依存を排除し、PKI/kubeconfig 生成を Swift で実装。
  kanata 起動時に PKI 不在なら自動生成する。

## 全体フロー（self-host モード）

```
kanata 起動 (controlPlane=on, self-host)
  └─ 1. PKIBootstrapper.ensurePKI(...)        → ~/.kanata/pki/* を冪等生成
  └─ 2. AdminKubeconfig.generate(...)          → ~/.kanata/admin.kubeconfig
  └─ 3. KubeconfigMerger.mergeNonDestructive   → ~/.kube/config に context "kanata" 追記
  └─ 4. kanata 自身の接続先を ~/.kanata/admin.kubeconfig に向ける
  └─ 5. 既存の KubeConfig.from(...) 以降（CP materialize 等）はそのまま
```

上記 1〜4 は現在の `KubeConfig.from(...)`（`KanataCommand.swift:163`）より**前**に実行する。

## self-host 判定（回帰防止の要）

- `controlPlane == "on"` かつ `--kubeconfig` がデフォルトのまま → **self-host モード**。
  PKI/admin kubeconfig を生成し、kanata 自身もそれを使う。
- `--kubeconfig` が明示指定された（デフォルトと異なる）または `controlPlane == "off"`
  → **外部クラスタ参加モード**。生成は一切せず既存挙動を維持する（M1〜M19 回帰防止）。
  - e2e (`e2e-m13.sh` 等) は `--kubeconfig` を明示渡すので必ずこちらに落ちる。

デフォルト判定が脆くならないよう、`--kubeconfig` のデフォルト値はセンチネル定数
（例 `KanataCommand.defaultKubeconfigPath`）として一箇所に定義し、実値比較で判定する。

## 命名 / パス定数

| 用途 | 値 |
| --- | --- |
| PKI ディレクトリ | `~/.kanata/pki`（`cpPkiDir` のデフォルト、既存） |
| admin kubeconfig（kanata 自身が使う） | `~/.kanata/admin.kubeconfig` |
| マージ先（ユーザーの kubectl） | `~/.kube/config` |
| cluster 名 | `kanata` |
| context 名 | `kanata` |
| user 名 | `kanata-admin` |
| apiserver URL | `https://<apiserverIP>:6443`（apiserverIP = podSubnet の `.2`） |
| 本番 pod-subnet | `192.168.210.0` → apiserver `192.168.210.2` |
| 証明書有効期限 | 3650 日（cp-bootstrap.sh 踏襲） |

## インターフェース契約（厳守）

### 担当 A: `Sources/ControlPlane/PKIBootstrapper.swift`

```swift
public enum PKIBootstrapper {
    /// PKI 一式を pkiDir に冪等生成する。
    /// 各証明書は .crt/.key の両方が既存ならスキップ（冪等）。
    /// cp-bootstrap.sh の PKI 生成と完全等価であること:
    ///   CN / O(system:masters 等) / SAN / extendedKeyUsage / basicConstraints / 有効期限。
    public static func ensurePKI(
        pkiDir: String,
        apiserverIP: String,
        etcdIP: String,
        logger: Logger
    ) throws
}
```

生成すべきファイル（`e2e/cp-bootstrap.sh` の 1〜14 と完全一致）:
`ca.{crt,key}`, `etcd/ca.{crt,key}`, `front-proxy-ca.{crt,key}`, `sa.{key,pub}`,
`apiserver.{crt,key}`, `apiserver-kubelet-client.{crt,key}`,
`front-proxy-client.{crt,key}`, `etcd/server.{crt,key}`, `etcd/peer.{crt,key}`,
`etcd/healthcheck-client.{crt,key}`, `apiserver-etcd-client.{crt,key}`,
`controller-manager.{crt,key}`, `scheduler.{crt,key}`, `admin.{crt,key}`,
および `controller-manager.conf` / `scheduler.conf`（kubeconfig 形式、担当 B の生成器を流用可）。

実装手段: `apple/swift-certificates` + `swift-crypto`（RSA 2048 / SHA256）。openssl は使わない。
Package.swift の依存追加は**担当 A のみ**が行う。

### 担当 B: `Sources/ControlPlane/AdminKubeconfig.swift` + `KubeconfigMerger.swift`

```swift
public enum AdminKubeconfig {
    /// pkiDir の ca.crt/admin.crt/admin.key を base64 埋め込みした kubeconfig を outPath に書く。
    @discardableResult
    public static func generate(
        pkiDir: String,
        apiserverIP: String,
        outPath: String,
        clusterName: String,   // "kanata"
        contextName: String,   // "kanata"
        userName: String,      // "kanata-admin"
        logger: Logger
    ) throws -> String
}

public enum KubeconfigMerger {
    /// adminKubeconfigPath の cluster/user/context を userKubeconfigPath に非破壊マージ。
    /// - 既存の同名 entry は上書き（再 install 冪等）。それ以外は温存。
    /// - current-context は変更しない（無ければ既存維持 / 完全新規時のみ未設定可）。
    /// - userKubeconfigPath が無ければ新規作成。dir も mkpath。
    /// - パーミッション 0600、atomic write（一時ファイル + rename）。
    public static func mergeNonDestructive(
        adminKubeconfigPath: String,
        into userKubeconfigPath: String,
        logger: Logger
    ) throws
}
```

YAML パース/シリアライズは既存依存の `Yams` を使う。

### 担当 C: `Sources/kanata/KanataCommand.swift` 統合

- `--kubeconfig` のデフォルトをセンチネル定数化し self-host 判定を実装。
- self-host 時、`KubeConfig.from(...)`（:163）より前に A→B を呼び、
  kanata 自身が読む kubeconfig パスを `~/.kanata/admin.kubeconfig` に差し替える。
- 失敗時はログを残して可能な限り継続（CP materialize の既存 catch と整合）。
- A/B の型シグネチャのみに依存。A/B が未完でもこの契約に対して実装を進めてよい。

### 担当 D: 配布 / ドキュメント

- `Formula/kanata.rb`: post_install / caveats を更新（PKI は kanata 起動時に自動生成される旨、
  kubectl context が `~/.kube/config` に追加され `kubectl config use-context kanata` で切替、を明記）。
  launchd plist 引数の変更が必要か C と確認（原則不要: controlPlane はデフォルト on）。
- `docs/user/`: getting-started / installation / configuration / networking を更新。
  「brew install だけで `kubectl --context kanata get nodes` が通る」導線を記載。
  current-context は奪わない点を明記。
- ADR: `docs/adr/0017-context-autogen.md` を新規作成（決定の記録）。
- コードには触れない。

### 担当 E: テスト / e2e / 最終検証

- ユニット: PKI 冪等性（2 回呼んで再生成しない）、生成 cert の CN/O/SAN/EKU 検証、
  kubeconfig 非破壊マージ（既存 context 温存・current-context 不変・再実行冪等）。
- 等価性: Swift 生成 cert が cp-bootstrap.sh（openssl）生成と同等に CP を起動できること。
- e2e: 本番相当（`--kubeconfig` 未指定・controlPlane=on）で `kubectl --context kanata get nodes`
  がグリーンになるフローを追加。既存 e2e（`--kubeconfig` 明示）が回帰しないことを確認。
- 最終全体ビルド（`swift build`）と既存テスト green をオーケストレーターへ報告。
- C 完了後に着手（テスト設計は先行可）。

## 実行ウェーブ

- Wave 1（並列）: A, B, D
- Wave 2: C（A/B 完了後、KanataCommand 統合 + 全体ビルド）
- Wave 3: E（C 完了後、検証）

統合・最終レビュー・ビルド確認はオーケストレーターが行う。
