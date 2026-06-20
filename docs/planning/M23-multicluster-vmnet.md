# M23: multi-cluster を可能にする vmnet ネットワーク所有モデルの再設計

> 次セッションで貼り付けて使う実装プロンプト。単独で完結するよう背景・制約・受け入れ基準を内包する。

## あなたへの依頼(プロンプト本体)

kanata の vmnet ネットワーク所有モデルを再設計し、**複数クラスタを同時に構築・稼働できる**ようにしてほしい。実装は Sonnet 20人程度のチームで分担し、リード(あなた)は自分では実装せず設計・統括・レビュー・検証に徹する。作業は git worktree `.claude/worktrees/formula-eng-f8`(または新規 worktree)で行い、ベースは `main`(M22 の修正一式 = shim per-cluster 名 / 制御ループ飢餓 / relay リーク / cm-scheduler kubeconfig / netd・shim・delete の vmnet 解放 が取り込まれた状態)。

### 解くべき問題

現状では **1クラスタが pod 数ぶんの vmnet 予約を独立に消費**し、macOS の vmnet 予約上限にすぐ達するため、複数クラスタを同時に立てられない。M21 でクラスタごとに独立プロセス(`io.kanata.*.<name>`)化したのに、この vmnet 上限が「同時クラスタ数」を縛ってしまっている。

### 根本原因(調査で確定済み)

macOS 26 の Virtualization/vmnet には次の制約がある(`VZVmnetNetworkDeviceAttachment.h` の注記):

> "a VM can only use the `network` that is created by the **same application process**. If a VM created by one application tries to use a `network` created by another application, starting the interface will fail."

- `vmnet_network_create` は network を**予約**する(寿命 = `vmnet_network_ref`、`CFRelease` で解放、プロセス死では解放されない)。
- 1つの network に**複数 VM をぶら下げられるのは同一プロセス内に限る**。
- kanata は **1 pod = 1 shim プロセス**なので、各 shim は netd の network を直接使えず `vmnet_network_create_with_serialization` で**自プロセス内に network を作り直す** → L2 identity は共有するが**予約は VM ごとに独立**。
- 結果、1クラスタ ≈ (pod 数 + 1) 個の予約を占有。multi-cluster でさらに掛け算 → 上限到達。

参考: `Sources/kanata-pod-shim/KanataPodShim.swift`(`vmnet_network_create_with_serialization` → `VmnetRefBox` → `VZVmnetNetworkDeviceAttachment(initWithNetwork:)` で VM にアタッチ)、`Sources/kanata-netd/main.swift`(network 所有プロセス)。

### 目標アーキテクチャ(案 A: VM を network 所有プロセスに集約)

macOS 26 の「network はプロセス所有」制約に逆らわず、**network を所有するプロセスが VM も抱える**形にする。

- 現: `netd`(network 所有)と `shim`×N(VM 所有)が別プロセス → serialization で共有 → 予約が VM 数ぶん
- 案A: **per-cluster の1プロセスが network を1つ作り、その中で当該クラスタの全 pod の `VZVirtualMachine` を起動**(各 pod は引き続き別 microVM だが、ホストする OS プロセスは1つに集約)。
  - 予約は **network 単位 = クラスタ単位**に激減。K クラスタ = K 予約で素直にスケール。
  - VM レベルの分離(各 pod が独立 microVM)は維持。失うのは「pod ごとに別 OS プロセス」という分離のみ。
  - これは apple/container 本来のモデル(1つの network manager プロセスが多数 VM/コンテナをホスト)に沿う。

### 進め方(段階を踏むこと。いきなり大改修しない)

1. **実測フェーズ(PoC 前の数字固め)**
   - 実機(macOS 26)で vmnet 予約の実上限を計測する小プログラム/手順を作り、「同時に成立する `vmnet_network_create` の数」「1 network に同一プロセスから何個の VM interface をアタッチできるか」を確認する。
   - `create_with_serialization` が本当に予約を1つ消費するか(別プロセスからの共有が予約増になるか)を実証する。
   - この数字で案Aの効果(K クラスタ同時可能になるか)を見積もる。
2. **設計フェーズ**
   - per-cluster の VM ホストプロセス(現 shim 群を集約した「pod host」)の責務・ライフサイクル・既存コンポーネント(PodController/PodRuntime/GatewayVM/netd)との関係を ADR にまとめる(ADR-0022 程度)。
   - netd を VM ホストに統合するか、別プロセスのまま VM ホストを新設するかを決める(統合が予約数最小)。
   - pod の起動/停止/crash 再起動/exit code 伝播・virtiofs 注入・per-pod IP 割当 を、集約プロセス内でどう実現するか設計。既存の shim RPC(StopPod/CreatePod 等)をプロセス内 API に置き換える形になる。
3. **PoC フェーズ**
   - 1クラスタを「1プロセスが network 所有 + 全 pod VM を内包」する形で起動できる最小実装を作り、`kubectl get pods -A` が全 Running になることを確認。
   - 2クラスタを**同時**に起動し、両方の control plane が Ready・vmnet 1001 が出ないことを確認(本タスクの主目的)。
4. **本実装 + 移行**
   - PoC を本実装に育て、既存 e2e(M12〜M22)を回す。
   - 後方互換/移行(既存の per-pod shim 経路の扱い、launchd plist の再編)を整理。

### 制約・gotcha(必ず踏まえる)

- **実装はチームメイト(Sonnet)に任せ、リードは実装しない。** 20人程度で分担(役割カテゴリ: 実測 / 設計・ADR / pod-host 実装 / 既存統合・移行 / e2e 検証 を各複数人で)。
- **vmnet 予約はプロセス死で解放されない**。集約プロセスも終了時に全 network/interface を `CFRelease` で graceful 解放すること(M22 で netd/shim に入れた `@_silgen_name("CFRelease")` + SIGTERM ハンドラ方式を踏襲)。SIGKILL は厳禁(リーク)。
- **検証で vmnet が枯渇したら reboot が要る**(リーク予約は回収不可)。e2e は「create → delete → create」を reboot 無しで回せることも確認項目に含める(M22 で対応済みだが回帰を見る)。
- `.build` に root 所有の残骸があり既定ビルドが落ちることがある。`swift build --scratch-path /tmp/...` で回避。
- 署名: `codesign --force --sign - --entitlements signing/vm.entitlements`(adhoc + `com.apple.security.virtualization`)。
- `create cluster` は root 不可・sudo 不要(launchd gui/<uid> ドメイン)。
- 実機 e2e は VM を起動する重い工程。ユーザーに sudo/reboot が要る操作は勝手に実行せず申告する。

### 受け入れ基準(Done の定義)

- **2つ以上のクラスタ(例 dev/test)を同時に `create cluster` でき、両方の control plane が Ready、`kubectl --context kanata-<name> get nodes/pods -A` が両方で正常**。
- vmnet 1クラスタあたりの予約消費が(VM 数ではなく)network 単位に削減されていることを実測で示す。
- `create → delete → create` を reboot 無しで連続実行できる(回帰なし)。
- 既存 e2e(control plane 起動・cm/scheduler Running 含む)が緑。

### 参照(このセッションでの確定事項)

- M22 修正の commit 群(`main` 取り込み済み): shim per-cluster 名 / proxy fail-fast + static pod 並列化 + relay teardown / cm-scheduler `.conf` 生成 / netd・shim CFRelease + delete が pod VM 停止。
- 関連ファイル: `Sources/kanata-netd/main.swift`, `Sources/kanata-pod-shim/KanataPodShim.swift`, `Sources/PodRuntime/PodRuntimeImpl.swift`, `Sources/PodController/`, `Sources/kanata/KanataCommand.swift`, `Sources/kanata/Commands/{Create,Delete}Cluster.swift`, `Sources/ClusterManager/`(ClusterPaths/LaunchdManager/ClusterRegistry)。
- 既存 ADR: ADR-0008(vmnet 共有の serialization)、ADR-0021(M21 multi-cluster 化)。本タスクは ADR-0008 の「プロセス跨ぎ共有」を見直すもの。
