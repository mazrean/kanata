# ADR-0021 — マルチクラスタ対応 (kind 互換 named clusters)

- Status: Accepted
- Date: 2026-06-19
- Deciders: mazrean

## Context

M19/M20 で `brew install` から launchd 自動起動・kubeconfig 自動追記まで完結したが、
現行アーキテクチャは「シングルトン 1 クラスタ」を前提としている。

具体的なシングルトン固定値:

| 項目 | 固定値 | 所在 |
|---|---|---|
| launchd netd ラベル | `io.kanata.netd` | `NetdXPC/NetdXPC.swift:21`, `kanata-netd/main.swift:86` |
| launchd kanata ラベル | `io.kanata.kanata` | `Formula/kanata.rb`, `Makefile:739` |
| netd Mach service 名 | `io.kanata.netd` | `NetdXPC/NetdXPC.swift:21` |
| 状態ルート | `~/.kanata/` | `KanataCommand.swift:56,81,130,134` |
| kubelet ポート | `10250` | `KanataCommand.swift:68` |
| pod-subnet | `192.168.210.0` (Formula) | `Formula/kanata.rb:73,113` |
| kubeconfig context 名 | `kanata` | `KanataCommand.swift:219` |
| kubeconfig cluster 名 | `kanata` | `KanataCommand.swift:219` |
| kubeconfig user 名 | `kanata-admin` | `KanataCommand.swift:220` |

目標: `kind` と同等の named cluster 操作体験を実現する。

```
kanata create cluster dev
kanata create cluster staging
kubectl --context kanata-dev get nodes
kubectl --context kanata-staging get nodes
```

**確定済みアーキテクチャ決定(本 ADR で再検討しない):**

1. **プロセスモデル = 1 クラスタ 1 独立プロセス**。
   `kanata create cluster <name>` がサブネット割当・per-cluster launchd ラベル・状態ディレクトリを確定し、
   plist を生成して launchd bootstrap する。
   各クラスタは独立した `kanata run-node --cluster <name>` プロセスを持つ(今日の `run()` 本体を移植)。

2. **明示的 create のみ**。`brew install` は自動クラスタ生成を行わない。
   M19/M20 の `post_install` 自動 bootstrap は廃止。plist の事前生成も不要。

3. **1 クラスタ 1 ノード(v1)**。現行のセルフホスト node==control-plane 構造を維持。
   状態モデルは将来のマルチノードを妨げない設計にするが、実装はしない。

---

## Decision

### A. Per-cluster 命名・パス体系

#### A-1. クラスタ名のサニタイズ規則

クラスタ名は CLI で受け取る任意文字列。launchd ラベル・ファイルパス・Mach service 名に埋め込むため、
以下の規則でサニタイズする:

- 使用可能文字: `[a-z0-9-]`(小文字英数字とハイフン)
- 長さ上限: 63 文字
- 先頭・末尾をハイフンにしてはいけない
- 入力が上記を満たさない場合は `kanata create cluster` が即エラーを返す

`ClusterPaths.sanitize(name:)` が唯一のサニタイズ関数。全モジュールはこの関数を経由した
検証済み名前を使う。

#### A-2. Per-cluster リソース一覧

| リソース | シングルトン(現在) | Per-cluster 形式 | 導出元 |
|---|---|---|---|
| launchd netd ラベル | `io.kanata.netd` | `io.kanata.netd.<name>` | `ClusterPaths.netdLabel` |
| launchd node ラベル | `io.kanata.kanata` | `io.kanata.kanata.<name>` | `ClusterPaths.nodeLabel` |
| netd Mach service 名 | `io.kanata.netd` | `io.kanata.netd.<name>` | `ClusterPaths.netdServiceName` |
| 状態ルートディレクトリ | `~/.kanata/` | `~/.kanata/clusters/<name>/` | `ClusterPaths.stateDir` |
| run ディレクトリ | `~/.kanata/run/` | `~/.kanata/clusters/<name>/run/` | `ClusterPaths.runDir` |
| PKI ディレクトリ | `~/.kanata/pki/` | `~/.kanata/clusters/<name>/pki/` | `ClusterPaths.pkiDir` |
| static-pods ディレクトリ | `~/.kanata/static-pods/` | `~/.kanata/clusters/<name>/static-pods/` | `ClusterPaths.staticPodsDir` |
| CoreDNS config ディレクトリ | `<runDir>/coredns/` | `~/.kanata/clusters/<name>/run/coredns/` | `ClusterPaths.coreDNSConfigDir` |
| admin.kubeconfig | `~/.kanata/admin.kubeconfig` | `~/.kanata/clusters/<name>/admin.kubeconfig` | `ClusterPaths.adminKubeconfigPath` |
| cluster メタデータ | (なし) | `~/.kanata/clusters/<name>/cluster.json` | `ClusterPaths.clusterMetadataPath` |
| netd plist | `share/kanata/io.kanata.netd.plist` | `~/.kanata/clusters/<name>/io.kanata.netd.<name>.plist` | `ClusterPaths.netdPlistPath` |
| node plist | `share/kanata/io.kanata.kanata.plist` | `~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist` | `ClusterPaths.nodePlistPath` |
| kubelet ポート | `10250` | 後述 A-4 参照 | `ClusterDescriptor.kubeletPort` |
| pod subnet | `192.168.210.0` | 後述 A-5 参照 | `ClusterDescriptor.subnet` |
| kubeconfig context 名 | `kanata` | `kanata-<name>` | `ClusterPaths.contextName` |
| kubeconfig cluster 名 | `kanata` | `kanata-<name>` | `ClusterPaths.kubeClusterName` |
| kubeconfig user 名 | `kanata-admin` | `kanata-<name>-admin` | `ClusterPaths.kubeUserName` |

**注**: gateway UID (`kanata-gateway`)・gateway socket・CoreDNS config dir はいずれも
`runDir` 相対パスで既に導出されている(`GatewayVM.swift`, `PodRuntimeImpl.swift:69`)。
`runDir` が per-cluster になれば、これらは自動的に分離される。変更不要。

#### A-3. kubeconfig context/current-context

- context 名: `kanata-<name>`  — kind の `kind-<name>` に対応する
- cluster 名: `kanata-<name>`
- user 名: `kanata-<name>-admin`

`create cluster` 時の振る舞い:
- `~/.kube/config` に `kanata-<name>` context を **非破壊追記**(`KubeconfigMerger.mergeNonDestructive` と同一ロジック)
- `current-context` は変更しない

`delete cluster` 時の振る舞い:
- `~/.kube/config` から `kanata-<name>` の cluster / user / context エントリを除去
- 削除したエントリが `current-context` だった場合は `current-context` を空文字にする

#### A-4. kubelet ポート割当

**方式: レジストリスキャン + 最小空きポート**

- ベースポート: `10250`
- 範囲: `10250 + 0` 〜 `10250 + 99`(最大 100 クラスタ)
- 割当ロジック: `ClusterRegistry` に登録済みの全クラスタの `kubeletPort` を収集し、
  `10250` から昇順に走査して未使用の最小値を採用する
- 割当はクラスタ作成時(`create cluster`)に決定し `cluster.json` に永続化する
- 理由: offset 計算は削除後の「穴」を再利用できない。最小空きポートなら穴を再利用できる

#### A-5. Subnet 割当

**方式: 192.168.<N>.0/24、N は 100〜199 レンジから最小空き値**

- 範囲: `192.168.100.0/24` 〜 `192.168.199.0/24`
- 割当ロジック: `SubnetAllocator` が登録済みクラスタの subnet を収集し、
  N=100 から昇順に走査して未使用の最小値を採用する
- 永続化: `ClusterDescriptor.subnet` として `cluster.json` に保存(永続化ファイルは per-cluster json に集約、別ファイルは作らない)
- 衝突回避: `SubnetAllocator.allocate()` は `ClusterRegistry` 全体をロックして走査する(actor で排他保証)
- netd M14 整合: netd が vmnet から実 subnet を read-back した場合は `ClusterDescriptor.subnet` を
  `actualSubnet` で上書き更新する(`ClusterRegistry.updateSubnet(name:actualSubnet:)`)
- 理由: 192.168.0.0〜99 は既存環境が使いやすいよう避ける。200 以上は M19/M20 の
  既存デフォルト `192.168.210.0` を上回るため衝突リスクが高い

**注**: 既存の brew install デフォルト `192.168.210.0` は新 create cluster 経路では使われない。
削除対象の M19/M20 auto-bootstrap が持っていた値であり、新クラスタはすべて `192.168.1xx.0` を使う。

---

### B. ClusterManager モジュール API

**新規モジュール**: `Sources/ClusterManager/`

Package.swift に `.target(name: "ClusterManager", dependencies: [...])` を追加する。
`kanata` ターゲットが `ClusterManager` に依存し、`ClusterManager` は `NetdXPC`・
`ControlPlane`・`KanataCore` に依存する。

#### B-1. ClusterDescriptor

```swift
// Sources/ClusterManager/ClusterDescriptor.swift

/// ディスクに永続化されるクラスタメタデータ。
/// cluster.json として ~/.kanata/clusters/<name>/cluster.json に保存される。
public struct ClusterDescriptor: Codable, Sendable {
    /// サニタイズ済みクラスタ名 ([a-z0-9-], 63 文字以内)
    public var name: String

    /// vmnet サブネットベース (例: "192.168.100.0")
    public var subnet: String

    /// kubelet HTTPS ポート (10250〜10349 の範囲)
    public var kubeletPort: Int

    /// kubeconfig context 名 (= "kanata-<name>")
    public var contextName: String

    /// netd Mach service 名 (= "io.kanata.netd.<name>")
    public var netdServiceName: String

    /// launchd netd ラベル (= "io.kanata.netd.<name>")
    public var netdLabel: String

    /// launchd node ラベル (= "io.kanata.kanata.<name>")
    public var nodeLabel: String

    /// 状態ルートディレクトリ (= "~/.kanata/clusters/<name>/")
    public var stateDir: String

    /// クラスタ作成日時 (ISO 8601)
    public var createdAt: Date

    /// クラスタ状態
    public var status: ClusterStatus
}

public enum ClusterStatus: String, Codable, Sendable {
    case creating   // create cluster 実行中
    case running    // launchd 登録済み・プロセス稼働中
    case stopped    // launchd bootout 済み
    case deleting   // delete cluster 実行中
}
```

#### B-2. ClusterPaths

```swift
// Sources/ClusterManager/ClusterPaths.swift

/// クラスタ名から全パス・ラベル・名前を導出する純粋な計算プロパティ群。
/// 他モジュールは絶対にパスをハードコードせず、必ずここを通す。
public struct ClusterPaths: Sendable {
    public let name: String   // サニタイズ済み
    private let home: String  // NSHomeDirectory()

    public init(name: String, home: String = NSHomeDirectory()) throws {
        try ClusterPaths.validate(name: name)
        self.name = name
        self.home = home
    }

    // MARK: - launchd / Mach service

    public var netdLabel: String       { "io.kanata.netd.\(name)" }
    public var nodeLabel: String       { "io.kanata.kanata.\(name)" }
    public var netdServiceName: String { "io.kanata.netd.\(name)" }

    // MARK: - ディレクトリ / ファイルパス

    public var clustersRoot: String    { "\(home)/.kanata/clusters" }
    public var stateDir: String        { "\(clustersRoot)/\(name)" }
    public var runDir: String          { "\(stateDir)/run" }
    public var pkiDir: String          { "\(stateDir)/pki" }
    public var staticPodsDir: String   { "\(stateDir)/static-pods" }
    public var coreDNSConfigDir: String{ "\(runDir)/coredns" }
    public var adminKubeconfigPath: String { "\(stateDir)/admin.kubeconfig" }
    public var clusterMetadataPath: String { "\(stateDir)/cluster.json" }
    public var netdPlistPath: String   { "\(stateDir)/io.kanata.netd.\(name).plist" }
    public var nodePlistPath: String   { "\(stateDir)/io.kanata.kanata.\(name).plist" }

    // MARK: - kubeconfig 名前

    public var contextName: String     { "kanata-\(name)" }
    public var kubeClusterName: String { "kanata-\(name)" }
    public var kubeUserName: String    { "kanata-\(name)-admin" }

    // MARK: - サニタイズ / バリデーション

    /// クラスタ名が命名規則を満たすか検証する。
    /// 満たさない場合は ClusterNameError を throw する。
    public static func validate(name: String) throws {
        // [a-z0-9-], 1〜63 文字, 先頭・末尾はハイフン不可
    }
}

public struct ClusterNameError: Error, CustomStringConvertible {
    public let description: String
}
```

#### B-3. ClusterRegistry

```swift
// Sources/ClusterManager/ClusterRegistry.swift

/// ~/.kanata/clusters/ 配下の cluster.json を走査して ClusterDescriptor を管理する。
/// per-cluster cluster.json を正とする。別途 index ファイルは持たない。
/// actor で排他制御し、マルチプロセス同時アクセスは考慮外(v1)。
public actor ClusterRegistry {
    private let clustersRoot: String

    public init(clustersRoot: String = "\(NSHomeDirectory())/.kanata/clusters") {
        self.clustersRoot = clustersRoot
    }

    /// 登録済み全クラスタの ClusterDescriptor を返す。
    public func list() throws -> [ClusterDescriptor]

    /// 指定名のクラスタを返す。存在しなければ nil。
    public func get(name: String) throws -> ClusterDescriptor?

    /// 新規クラスタを永続化する。同名が既にあれば ClusterRegistryError.alreadyExists を throw。
    public func add(_ descriptor: ClusterDescriptor) throws

    /// クラスタメタデータを更新する(status 変更・subnet 上書き等)。
    public func update(_ descriptor: ClusterDescriptor) throws

    /// クラスタを削除する。cluster.json のみ削除(ディレクトリ削除は ClusterLifecycle が行う)。
    public func remove(name: String) throws
}

public enum ClusterRegistryError: Error {
    case alreadyExists(String)
    case notFound(String)
    case ioError(Swift.Error)
}
```

#### B-4. SubnetAllocator

```swift
// Sources/ClusterManager/SubnetAllocator.swift

/// 192.168.100.0/24 〜 192.168.199.0/24 の範囲でサブネットを排他的に割り当てる。
/// ClusterRegistry に依存し、登録済み全クラスタの subnet を参照して最小空き N を決定する。
public struct SubnetAllocator: Sendable {

    /// 使用中サブネット (192.168.<N>.0 形式) の集合をもとに、
    /// 次の空きサブネットを返す。範囲は N=100〜199。
    /// 空きがなければ SubnetExhaustedError を throw する。
    public static func allocate(usedSubnets: Set<String>) throws -> String

    /// サブネット文字列 (例: "192.168.105.0") を解放する(ClusterRegistry.remove 後に不要になる)。
    /// 実際の解放は ClusterRegistry から該当クラスタが消えた時点で自動的に反映されるため、
    /// このメソッドは主にテスト用途。
    public static func free(subnet: String, from usedSubnets: inout Set<String>)
}

public struct SubnetExhaustedError: Error, CustomStringConvertible {
    public let description: String
}
```

#### B-5. LaunchdManager

```swift
// Sources/ClusterManager/LaunchdManager.swift

/// クラスタ per-cluster plist の生成と launchd への登録・削除を行う。
public struct LaunchdManager: Sendable {

    // MARK: - Plist 生成

    /// netd plist の XML 文字列を生成して返す。
    /// plist は ClusterPaths.netdPlistPath に書き出す前に呼ぶ。
    public static func netdPlistContent(
        paths: ClusterPaths,
        descriptor: ClusterDescriptor,
        netdBinaryPath: String,     // kanata-netd の絶対パス
        kernelPath: String,
        natKernelPath: String,
        artifactsDir: String,
        homeDir: String
    ) -> String

    /// node (kanata run-node) plist の XML 文字列を生成して返す。
    public static func nodePlistContent(
        paths: ClusterPaths,
        descriptor: ClusterDescriptor,
        kanataBinaryPath: String,   // kanata の絶対パス
        shimBinaryPath: String,
        kernelPath: String,
        natKernelPath: String,
        artifactsDir: String,
        homeDir: String
    ) -> String

    // MARK: - launchd 操作

    /// netd を bootstrap する。bootout → bootstrap の順(冪等)。
    public static func bootstrapNetd(paths: ClusterPaths, userID: uid_t) throws

    /// node を bootstrap する。bootout → bootstrap の順(冪等)。
    public static func bootstrapNode(paths: ClusterPaths, userID: uid_t) throws

    /// netd を bootout する。未登録なら何もしない。
    public static func bootoutNetd(paths: ClusterPaths, userID: uid_t) throws

    /// node を bootout する。未登録なら何もしない。
    public static func bootoutNode(paths: ClusterPaths, userID: uid_t) throws
}
```

#### B-6. 既存定数の移行対応

以下の既存定数は **`ClusterPaths` から導出する値に置き換える**。
定数自体は削除または `@deprecated` にする。

| 既存定数 | ファイル | 置き換え先 |
|---|---|---|
| `netdServiceName = "io.kanata.netd"` | `NetdXPC/NetdXPC.swift:21` | `ClusterPaths.netdServiceName` を引数で渡す |
| `Kanata.adminKubeconfigPath` | `KanataCommand.swift:56` | `ClusterPaths.adminKubeconfigPath` |
| `Kanata.defaultKubeconfigPath` | `KanataCommand.swift:51` | 変更なし(外部クラスタ参加モードで引き続き使用) |
| `clusterName: "kanata"` | `KanataCommand.swift:219` | `ClusterPaths.kubeClusterName` |
| `contextName: "kanata"` | `KanataCommand.swift:219` | `ClusterPaths.contextName` |
| `userName: "kanata-admin"` | `KanataCommand.swift:220` | `ClusterPaths.kubeUserName` |

`NetdClient.init()` が使っている `netdServiceName` 定数は **引数付き init** を追加して対応する:

```swift
// NetdXPC.swift に追加(既存の init() は後方互換のため残す)
public init(serviceName: String) { ... }
```

---

### C. CLI 設計

#### C-1. サブコマンド木

```
kanata                              ← Kanata (AsyncParsableCommand)
├── create                          ← Create (ParsableCommand)
│   └── cluster <name> [flags]      ← CreateCluster (AsyncParsableCommand)
├── delete                          ← Delete (ParsableCommand)
│   └── cluster <name>              ← DeleteCluster (AsyncParsableCommand)
├── get                             ← Get (ParsableCommand)
│   └── clusters                    ← GetClusters (AsyncParsableCommand)
├── kubeconfig [<name>]             ← Kubeconfig (AsyncParsableCommand)
└── run-node                        ← RunNode (AsyncParsableCommand) [内部サブコマンド]
    --cluster <name>
    (+ 既存の --kernel-path / --node-name / ... フラグ群)
```

今日の `Kanata.run()` 本体は `RunNode.run()` に移植する。
`Kanata` 自体は `CommandConfiguration(subcommands: [...])` を持つルートグループになる。

#### C-2. kanata create cluster

```swift
struct CreateCluster: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "cluster")

    @Argument(help: "Cluster name ([a-z0-9-], max 63 chars).")
    var name: String

    // オプション: 省略時は SubnetAllocator / kubelet port allocator が自動決定
    @Option(help: "Pod subnet base (default: auto-allocate from 192.168.100.0/24 range).")
    var podSubnet: String = ""

    @Option(help: "kubelet port (default: auto-allocate from 10250+).")
    var kubeletPort: Int = 0

    // 以下は run-node と同一デフォルト値
    @Option(help: "Path to the Linux kernel image.")
    var kernelPath: String = ...

    @Option(help: "Path to the NAT-enabled kernel image.")
    var natKernelPath: String = ...

    @Option(help: "Directory for OCI image cache.")
    var artifactsDir: String = ...

    @Option(help: "Node name (default: hostname).")
    var nodeName: String = ProcessInfo.processInfo.hostName

    mutating func run() async throws { ... }
}
```

create cluster の処理順序:
1. `ClusterPaths.validate(name:)` でバリデーション
2. `ClusterRegistry.get(name:)` で重複確認
3. `SubnetAllocator.allocate(usedSubnets:)` でサブネット確定(--pod-subnet 指定時はスキップ)
4. kubelet ポート確定(--kubelet-port 指定時はスキップ)
5. `ClusterDescriptor` 構築 + `ClusterRegistry.add(_:)` で永続化(status: .creating)
6. `FileManager` で stateDir 以下を mkpath
7. `PKIBootstrapper.ensurePKI(...)` で PKI 生成
8. `AdminKubeconfig.generate(...)` で admin.kubeconfig 生成
9. `KubeconfigMerger.mergeNonDestructive(...)` で `~/.kube/config` に追記
10. `LaunchdManager.netdPlistContent(...)` → `netdPlistPath` に書き出し
11. `LaunchdManager.nodePlistContent(...)` → `nodePlistPath` に書き出し
12. `LaunchdManager.bootstrapNetd(...)` — netd を先に起動
13. `LaunchdManager.bootstrapNode(...)` — node を起動
14. `ClusterRegistry.update(...)` で status: .running
15. "Cluster <name> created. Use: kubectl --context kanata-<name> get nodes" を表示

#### C-3. kanata delete cluster

```swift
struct DeleteCluster: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "cluster")

    @Argument(help: "Cluster name to delete.")
    var name: String

    @Flag(help: "Skip confirmation prompt.")
    var force: Bool = false
}
```

delete cluster の処理順序:
1. `ClusterRegistry.get(name:)` で存在確認(なければエラー)
2. `--force` でなければ確認プロンプト
3. `ClusterRegistry.update(...)` で status: .deleting
4. `LaunchdManager.bootoutNode(...)` — node を先に停止
5. `LaunchdManager.bootoutNetd(...)` — netd を停止
6. `~/.kube/config` から `kanata-<name>` エントリを削除(KubeconfigMerger に削除 API 追加)
7. `FileManager.removeItem(at: stateDir)` で状態ディレクトリ全削除
8. `ClusterRegistry.remove(name:)` でメタデータ削除

#### C-4. kanata get clusters

```swift
struct GetClusters: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "clusters")

    @Flag(name: .long, help: "Output as JSON.")
    var json: Bool = false
}
```

出力形式(デフォルト):
```
NAME        STATUS    KUBELET-PORT  SUBNET           CONTEXT
dev         running   10250         192.168.100.0    kanata-dev
staging     running   10251         192.168.101.0    kanata-staging
```

#### C-5. kanata kubeconfig

```swift
struct Kubeconfig: AsyncParsableCommand {
    @Argument(help: "Cluster name (default: list all kanata contexts).")
    var name: String?

    @Flag(help: "Merge into ~/.kube/config (non-destructive).")
    var merge: Bool = false
}
```

引数なしで全 kanata context を `~/.kube/config` に再マージ(冪等)。
引数あり(`<name>`)で指定クラスタの admin.kubeconfig を stdout に出力。

#### C-6. kanata run-node (内部サブコマンド)

```swift
struct RunNode: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run-node",
        // 内部コマンドであることを明示; `kanata --help` に表示させない
        shouldDisplay: false
    )

    @Option(help: "Cluster name (required).")
    var cluster: String

    // 以下は既存 Kanata の全フラグをそのまま移植(後方互換維持)
    @Option var kernelPath: String = ...
    @Option var nodeName: String = ...
    @Option var kubeletPort: Int = 10250
    @Option var netdService: String = "io.kanata.netd"
    @Option var runDir: String = ...
    @Option var podSubnet: String = ...
    // ... 以下略 ...

    mutating func run() async throws {
        // 今日の Kanata.run() 本体をそのまま移植
        // ClusterDescriptor を読み込み、各フラグのデフォルト値をそれで上書きする
        // (plist の ProgramArguments が明示的に渡す値を優先)
    }
}
```

`run-node` が `ClusterDescriptor` をロードするタイミング: 起動直後に
`ClusterRegistry.get(cluster:)` を呼び、`descriptor.subnet` / `descriptor.kubeletPort` / 各パスを
ロードする。plist の `ProgramArguments` に明示された値はそれを上書きできる(後方互換)。

---

### D. launchd ライフサイクル

#### D-1. plist テンプレート

**netd plist** (`io.kanata.netd.<name>.plist`):

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>io.kanata.netd.{{NAME}}</string>
    <key>ProgramArguments</key>
    <array>
        <string>{{NETD_BINARY}}</string>
        <string>--subnet</string>
        <string>{{SUBNET}}</string>
        <string>--mask</string>
        <string>255.255.255.0</string>
    </array>
    <key>MachServices</key>
    <dict>
        <key>io.kanata.netd.{{NAME}}</key>
        <true/>
    </dict>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>/tmp/kanata-netd-{{NAME}}.log</string>
    <key>StandardErrorPath</key>
    <string>/tmp/kanata-netd-{{NAME}}.log</string>
</dict>
</plist>
```

**node plist** (`io.kanata.kanata.<name>.plist`):

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>io.kanata.kanata.{{NAME}}</string>
    <key>ProgramArguments</key>
    <array>
        <string>{{KANATA_BINARY}}</string>
        <string>run-node</string>
        <string>--cluster</string>
        <string>{{NAME}}</string>
        <string>--kernel-path</string>
        <string>{{KERNEL_PATH}}</string>
        <string>--nat-kernel-path</string>
        <string>{{NAT_KERNEL_PATH}}</string>
        <string>--shim-binary</string>
        <string>{{SHIM_BINARY}}</string>
        <string>--artifacts-dir</string>
        <string>{{ARTIFACTS_DIR}}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>/tmp/kanata-{{NAME}}.log</string>
    <key>StandardErrorPath</key>
    <string>/tmp/kanata-{{NAME}}.log</string>
    <key>WorkingDirectory</key>
    <string>{{STATE_DIR}}</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>{{HOME_DIR}}</string>
    </dict>
</dict>
</plist>
```

**注意**: `--pod-subnet`・`--kubelet-port`・`--run-dir` 等の per-cluster 値は `run-node` 内で
`ClusterDescriptor` から直接ロードするため、plist の `ProgramArguments` には含めない。
これにより plist の再生成なしに `cluster.json` の更新だけで値を変更できる。

#### D-2. bootstrap/bootout 順序

**create**:
1. netd plist を書き出す
2. node plist を書き出す
3. `launchctl bootstrap gui/<UID> <netd-plist>` — netd 先行起動(Mach service 先にアドバタイズ)
4. `launchctl bootstrap gui/<UID> <node-plist>` — node 起動

**delete**:
1. `launchctl bootout gui/<UID> <node-plist>` — node を先に停止
2. `launchctl bootout gui/<UID> <netd-plist>` — netd を停止
3. plist ファイルは stateDir 削除時に消える

**冪等性**: bootstrap 前に bootout を試みる(`2>/dev/null || true` 相当)。

#### D-3. brew install との関係

`brew install` は **plist を生成しない**。`post_install` は `var/kanata/` ディレクトリ作成のみ。
クラスタ名が brew install 時点では未知であるため、plist は `create cluster` 時に初めて生成される。

M19/M20 の `post_install` における `launchctl bootstrap` 呼び出しは **削除する**。

---

### E. PKI / kubeconfig / CP manifest で変更が必要な値

以下のハードコード値を per-cluster パラメータに変更する。

#### E-1. PKIBootstrapper

現在:
```swift
PKIBootstrapper.ensurePKI(pkiDir: cpPkiDir, apiserverIP: apiserverIP, etcdIP: etcdIP, logger: logger)
```

変更点:
- `pkiDir` は `ClusterPaths.pkiDir` から渡す(変更なし、引数として既に外部化済み)
- CA の CN `"kubernetes"` は全クラスタ共通のまま(変更不要)
- `apiserverIP` / `etcdIP` はサブネットから `.2`/`.3` を導出する既存ロジックを維持

変更不要。`pkiDir` が per-cluster になれば自動的に分離される。

#### E-2. AdminKubeconfig

現在:
```swift
AdminKubeconfig.generate(
    pkiDir: cpPkiDir,
    apiserverIP: apiserverIP,
    outPath: Kanata.adminKubeconfigPath,   // 固定 "~/.kanata/admin.kubeconfig"
    clusterName: "kanata",                  // 固定
    contextName: "kanata",                  // 固定
    userName: "kanata-admin",               // 固定
    logger: logger
)
```

変更後:
```swift
AdminKubeconfig.generate(
    pkiDir: paths.pkiDir,
    apiserverIP: apiserverIP,
    outPath: paths.adminKubeconfigPath,
    clusterName: paths.kubeClusterName,    // "kanata-<name>"
    contextName: paths.contextName,        // "kanata-<name>"
    userName: paths.kubeUserName,          // "kanata-<name>-admin"
    logger: logger
)
```

`AdminKubeconfig.generate` の **シグネチャは変更なし**。呼び出し側で `ClusterPaths` から値を渡す。

#### E-3. KubeconfigMerger

`mergeNonDestructive` は変更なし。
**追加 API**: 削除用 `removeCluster(name:from:logger:)` を追加する。

```swift
// KubeconfigMerger に追加
public static func removeCluster(
    contextName: String,
    clusterName: String,
    userName: String,
    from kubeconfigPath: String,
    logger: Logger
) throws
```

#### E-4. ControlPlaneStaticPods / manifest テンプレート

現在の manifest テンプレートに含まれる固定値:

| 項目 | 現在の値 | 変更後 |
|---|---|---|
| `--service-cluster-ip-range` | `10.96.0.0/12` | `ClusterDescriptor` のフィールドとして保持(v1 は `10.96.0.0/12` 固定、拡張に備えてパラメータ化) |
| `--cluster-domain` | `cluster.local` | 同上(v1 固定) |
| `--etcd-servers` URL | `etcd` 固定 IP | per-cluster subnet から `.3` を導出する既存ロジックを維持 |
| `clusterDNS` | `10.96.0.10` | `ClusterDescriptor.clusterDNS`(v1 は `10.96.0.10` 固定) |

v1 では `serviceCIDR`・`clusterDomain`・`clusterDNS` は全クラスタ `10.96.0.0/12` / `cluster.local` / `10.96.0.10` 固定。
将来の拡張に備えて `ClusterDescriptor` にフィールドを追加するが、v1 では変更できない。

**変更が必要なのは `pkiDir` / `apiserverIP` / `etcdIP` / `coreDNSIP` / `coreDNSConfigDir`** のみ。
これらはすでに `ControlPlaneStaticPods.Parameters` の引数として外部化されており、
`ClusterPaths` から渡せばよい。`ControlPlaneStaticPods.materialize` のシグネチャ変更は不要。

#### E-5. NetdXPC / NetdClient

```swift
// NetdXPC.swift の変更
// 既存: public let netdServiceName = "io.kanata.netd"
// 維持するが @deprecated 注釈を付ける

// NetdClient に追加
public init(serviceName: String) {
    let conn = xpc_connection_create_mach_service(serviceName, nil, 0)
    xpc_connection_set_event_handler(conn) { _ in }
    xpc_connection_activate(conn)
    self.connection = conn
}
```

`kanata-netd/main.swift` の `netdServiceName` 参照を `--netd-service` CLI 引数に置き換える:
```swift
// kanata-netd が起動時に受け取る Mach service 名
@Option(help: "Mach service name to advertise.")
var netdService: String = "io.kanata.netd"  // 後方互換デフォルト
```

`PodRuntimeImpl` はすでに `netdService: String` を引数で受け取っているため変更なし
(`PodRuntimeImpl.swift:68`)。

---

### F. 作業分解

依存順序でソートした 14 作業項目。並列実行できるものは同一グループに記載する。

#### グループ 0 — 基盤(全作業項目がここに依存)

**F-0: ClusterManager モジュール骨格 + ClusterPaths**
- オーナー: (1 名専任)
- ファイル: `Sources/ClusterManager/` (新規), `Package.swift`
- 成果物: `ClusterPaths`, `ClusterNameError`, `ClusterDescriptor`, `ClusterStatus` を実装し
  `ClusterManager` ターゲットを `Package.swift` に登録する
- 依存: なし
- 公開 API: `ClusterPaths.init(name:home:)`, `ClusterPaths.validate(name:)`, `ClusterDescriptor`

**Package.swift はこのオーナーが単独管理する。他の全 F-N は追加依存を F-0 オーナーに PR で依頼する。**

---

#### グループ 1 — レジストリ + アロケータ(F-0 完了後)

**F-1: ClusterRegistry**
- オーナー: (1 名専任)
- ファイル: `Sources/ClusterManager/ClusterRegistry.swift`
- 成果物: `ClusterRegistry` actor (list/get/add/update/remove)、cluster.json の Codable シリアライズ
- 依存: F-0
- 公開 API: `ClusterRegistry` の全 public メソッド

**F-2: SubnetAllocator + kubelet port allocator**
- オーナー: (1 名専任)
- ファイル: `Sources/ClusterManager/SubnetAllocator.swift`
- 成果物: `SubnetAllocator.allocate(usedSubnets:)`, port allocator ロジック
- 依存: F-0
- 公開 API: `SubnetAllocator.allocate(usedSubnets:)`

これら 2 作業は F-0 後に並列実行できる。

---

#### グループ 2 — launchd + KubeconfigMerger 拡張(F-1 完了後)

**F-3: LaunchdManager**
- オーナー: (1 名専任)
- ファイル: `Sources/ClusterManager/LaunchdManager.swift`
- 成果物: `LaunchdManager.netdPlistContent(...)`, `LaunchdManager.nodePlistContent(...)`,
  `bootstrap/bootout` ラッパー関数群
- 依存: F-0, F-1
- 公開 API: `LaunchdManager` の全 public static メソッド

**F-4: KubeconfigMerger 拡張 (removeCluster)**
- オーナー: (1 名専任)
- ファイル: `Sources/ControlPlane/KubeconfigMerger.swift`
- 成果物: `KubeconfigMerger.removeCluster(contextName:clusterName:userName:from:logger:)`
- 依存: F-0(ClusterPaths を引数型として使う)
- 公開 API: `removeCluster(...)` の追加

**F-5: NetdXPC / kanata-netd サービス名パラメータ化**
- オーナー: (1 名専任)
- ファイル: `Sources/NetdXPC/NetdXPC.swift`, `Sources/kanata-netd/main.swift`
- 成果物: `NetdClient.init(serviceName:)` 追加, `kanata-netd` に `--netd-service` フラグ追加
- 依存: F-0
- 公開 API: `NetdClient.init(serviceName:)`, `netdServiceName` に `@available(*, deprecated)` 注釈

グループ 2 の F-3/F-4/F-5 は F-1 完了後に並列実行できる(F-4/F-5 は F-1 不要のため F-0 後でも可)。

---

#### グループ 3 — CLI + run-node リファクタ(F-1/F-2/F-3 完了後)

**F-6: RunNode サブコマンド(KanataCommand.swift リファクタ)**
- オーナー: (1 名専任・他が触れない)
- ファイル: `Sources/kanata/KanataCommand.swift`
- 成果物: `Kanata` をルートグループに変更し、既存 `run()` を `RunNode.run()` に移植。
  `--cluster` フラグ追加。`ClusterDescriptor` をロードして各パスに差し込む。
- 依存: F-0, F-1, F-3, F-5
- 公開 API: なし(実行バイナリ)

**KanataCommand.swift はこのオーナーが単独管理する。**

**F-7: CreateCluster / DeleteCluster / GetClusters / Kubeconfig サブコマンド**
- オーナー: (1 名専任)
- ファイル: `Sources/kanata/Commands/CreateCluster.swift` (新規),
  `Sources/kanata/Commands/DeleteCluster.swift` (新規),
  `Sources/kanata/Commands/GetClusters.swift` (新規),
  `Sources/kanata/Commands/Kubeconfig.swift` (新規)
- 成果物: 各サブコマンドの実装
- 依存: F-0, F-1, F-2, F-3, F-4, F-6
- 公開 API: なし(実行バイナリ)

F-6 と F-7 は `KanataCommand.swift` と別ファイルなら並列実行できるが、
`Kanata` の `subcommands:` リストへの追記が必要なため F-6 完了後のほうが安全。

---

#### グループ 4 — Formula/Makefile 更新(F-7 完了後)

**F-8: Formula/kanata.rb 更新(post_install 廃止)**
- オーナー: (1 名専任・他が触れない)
- ファイル: `Formula/kanata.rb`
- 成果物: `post_install` から launchd bootstrap を削除。caveats を新 CLI に対応した内容に更新。
- 依存: F-7
- 公開 API: なし

**Formula/kanata.rb はこのオーナーが単独管理する。**

**F-9: Makefile 更新**
- オーナー: (1 名専任・他が触れない)
- ファイル: `Makefile`
- 成果物: `kanata-install` / `netd-install` ターゲットを新 CLI (`kanata create cluster`) を呼ぶ形に変更。
  または開発者専用の `make install-dev` として別途定義し既存ターゲットは deprecate。
- 依存: F-7

**Makefile はこのオーナーが単独管理する。**

---

#### グループ 5 — テスト + e2e 更新(F-6/F-7 完了後)

**F-10: ClusterManager 単体テスト**
- オーナー: (1 名専任)
- ファイル: `Tests/ClusterManagerTests/` (新規)
- 成果物: `ClusterPaths`, `ClusterRegistry`, `SubnetAllocator`, `LaunchdManager` の単体テスト
- 依存: F-0, F-1, F-2, F-3

**F-11: ControlPlane テスト更新**
- オーナー: (1 名専任)
- ファイル: `Tests/ControlPlaneTests/`
- 成果物: `PKIBootstrapper`, `AdminKubeconfig`, `KubeconfigMerger` テストを
  per-cluster パス(`ClusterPaths` 使用)に対応させる。`removeCluster` テストを追加。
- 依存: F-0, F-4

**F-12: e2e スクリプト更新**
- オーナー: (1 名専任)
- ファイル: `e2e/*.sh`
- 成果物: `kanata create cluster <name>` / `kanata delete cluster <name>` を使う形に e2e を更新。
  `--kubeconfig` 明示渡しの外部クラスタ参加モードは引き続き維持(回帰防止)。
- 依存: F-7

---

#### グループ 6 — ADR / docs 更新

**F-13: ADR-0015 / ADR-0017 の Superseded 注記追加**
- オーナー: (1 名専任)
- ファイル: `docs/adr/0015-homebrew-release-distribution.md`,
  `docs/adr/0017-context-autogen.md`,
  `docs/user/installation.md` (更新)
- 成果物: 廃止・変更点の記録。新 CLI のユーザー向け説明。
- 依存: F-7

---

#### ホットスポットファイル (単独オーナー必須)

| ファイル | 理由 | オーナー割当 |
|---|---|---|
| `Sources/kanata/KanataCommand.swift` | CLI ルートの全体構造を変える。全サブコマンドが間接的に影響を受ける | F-6 オーナー |
| `Package.swift` | target / dependency 追加が全員に影響する | F-0 オーナー |
| `Makefile` | `kanata-install` / `netd-install` ターゲット変更が開発者フローに直撃 | F-9 オーナー |
| `Formula/kanata.rb` | post_install 変更が brew ユーザーに直撃 | F-8 オーナー |

---

### G. 後方互換 / 回帰注記

#### G-1. 外部クラスタ参加モードの維持

`kanata run-node --cluster <name>` 内で、`ClusterDescriptor` が存在しない場合(= `--cluster` 未指定
または旧 `kanata` 直接起動)は **外部クラスタ参加モード**にフォールバックし、
`--kubeconfig` フラグを優先する。

e2e スクリプト(`e2e-m13.sh` 等)は `--kubeconfig` を明示渡しするため、
必ず外部クラスタ参加モードになる。この経路は M1〜M20 と完全後方互換。

#### G-2. 既存 ControlPlaneTests の影響

`PKIBootstrapper`, `AdminKubeconfig`, `KubeconfigMerger`, `ControlPlaneStaticPods` の
シグネチャは変更しない。テストで渡すパスを `ClusterPaths` ベースのパスに変更するだけで対応できる。
既存テストは **F-11** でまとめて更新し、F-4 より先に回帰させない。

#### G-3. netd Mach service 名の後方互換

`netdServiceName = "io.kanata.netd"` 定数は残す(非推奨注釈のみ)。
`kanata-netd` の `--netd-service` フラグのデフォルト値を `"io.kanata.netd"` にすることで、
既存の `make netd-install` / plist が変更なしに動き続ける。

#### G-4. self-host 判定ロジック

現在の `isSelfHostMode` 判定(`controlPlane == "on" && kubeconfig == defaultKubeconfigPath`)は
`RunNode` に移植する際、**`--cluster` が指定されている場合は常に self-host モード**になるよう変更する。
`--cluster` 未指定で旧フラグセットを使う場合は従来ロジックを維持する。

#### G-5. M14 netd subnet 整合

`queryNetdSubnet()` が `NetdClient()` をデフォルトコンストラクタで呼んでいる箇所を
`NetdClient(serviceName: paths.netdServiceName)` に変更する。
変更ファイルは `KanataCommand.swift` のみ(F-6 オーナーが担当)。

---

## Consequences

- `brew install` 後にクラスタが自動起動しなくなる。ユーザーは `kanata create cluster <name>` を実行する必要がある。
- 複数クラスタが同一ホストで独立プロセスとして稼働でき、`kubectl --context kanata-<name>` で切り替えられる。
- クラスタ名を命名できるため、`dev` / `staging` / `ci` 等の用途別 cluster 管理が可能になる。
- `ClusterPaths` が唯一のパス導出源となり、ハードコードされたパス・ラベルが排除される。
- `Package.swift` への `ClusterManager` ターゲット追加により、ビルド時間が若干増加する。
- `~/.kanata/clusters/` 以下のディレクトリ構造が v1 の永続化形式として確定する。
  将来のスキーマ変更は `ClusterDescriptor` の Codable 移行で対応する。
- e2e テスト(`--kubeconfig` 明示渡し)は変更なしで回帰しない。
- 既存ユーザーが M19/M20 のシングルトン launchd 登録(label `io.kanata.kanata`)を持っている場合、
  移行手順が必要になる。ユーザー向けドキュメントで明示する(F-13 担当)。
