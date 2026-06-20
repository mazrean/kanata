# ADR-0022 — vmnet 予約モデル再設計: pod-host への network 所有と VM の集約

- Status: Proposed
- Date: 2026-06-20
- Deciders: mazrean

## Context

### 問題: multi-cluster が vmnet 予約上限で詰まる

ADR-0021 (M21) でクラスタごとに独立プロセス (`io.kanata.*.<name>`) を起動できるようにした。
しかし vmnet ネットワーク所有モデルが「1 pod = 1 vmnet 予約」のままのため、
同時に立てられるクラスタ数が vmnet 予約上限に縛られている。

現状 1 クラスタが消費する vmnet 予約は **7+N** である:

| 予約の出どころ | 個数 | 所在 |
|---|---|---|
| netd の `vmnet_network_create` | 1 | `kanata-netd/main.swift:179` |
| gateway 擬似 pod の shim (`create_with_serialization`) | 1 | `KanataPodShim.swift:588` |
| CP static pod (apiserver / etcd / cm / scheduler / coredns) の shim | 5 | 各 shim が 1 予約 |
| app pod N 本の shim | N | 各 shim が 1 予約 |

netd の `vmnet_network_create` が 1、残り 6+N が各 shim **別プロセス**による独立予約である。
予約が「別プロセスごとに 1」起きる仕組みは下の「真因の精密化」を参照
(`create_with_serialization` を呼ぶこと自体ではなく、shim が別 OS プロセスであることが効いている)。

K クラスタを同時に立てると合計 `K * (7+N)` の予約が要る。掛け算で上限到達する。
M21 でプロセスはクラスタごとに分かれたが、予約消費モデルは旧来のままで、
「同時クラスタ数」を直接縛る要因が残った。

### 根本原因: macOS 26 の「network はプロセス所有」制約

`VZVmnetNetworkDeviceAttachment.h` の注記:

> "a VM can only use the `network` that is created by the **same application process**.
> If a VM created by one application tries to use a `network` created by another application,
> starting the interface will fail."

ADR-0008 はこの制約を「netd が `vmnet_network_create` で network を所有 →
`vmnet_network_copy_serialization` の raw `xpc_object_t` を XPC で配布 →
各 shim が `vmnet_network_create_with_serialization` で **自プロセス内に network を復元**」
という方式で回避した。L2 identity は共有される。

**真因の精密化(spike-m23-vmnet-census で確定、2026-06-20)**:
当初は「`create_with_serialization` が予約を 1 つずつ消費する」と理解していたが、
これは**同一プロセス内では誤り**である。実測では同一 blob を同一プロセス内で 3 回 deserialize しても
**予約消費は 0**(残予約が不変)だった。正しくは:

> **vmnet 予約は「プロセス × 別 network」に紐づく。** 同一プロセス内の deserialize は無料。

したがって現行モデルで予約が増える本当の理由は「`create_with_serialization` を呼ぶこと」ではなく、
**1 pod = 1 別プロセス(shim)であること**。各 shim が**別 OS プロセス**として network を保持するから、
プロセスごとに 1 予約を起こす(= **cross-process が真因**)。
これにより案Aの効きどころは「deserialize をやめる」ことではなく「**VM を 1 プロセスに集約する**」ことだと整理し直される。
統合案で `create_with_serialization` / netd / NetdXPC を捨てるのは、予約面というより**簡素化**(プロセス・XPC 配布の削減)の利得である。
※ cross-process あたりの予約コスト(別プロセス N 個で予約が N 増えること)は本 spike では直接未測であり、
根拠は既存の `spike-two-shim` と実運用で観測された vmnet 1001 枯渇症状である(**要確認**)。

- vmnet 予約の寿命 = `vmnet_network_ref`。`CFRelease` で解放され、**プロセス死では解放されない**。
- ホスト全体の同時 `vmnet_network_create` 上限 = **32**(spike 実測、33 個目で 1001=VMNET_FAILURE)。
- 枯渇するとリーク予約は回収不可で、**reboot が必要**になる。
- M22 で netd / shim / `delete cluster` に `@_silgen_name("CFRelease")` + SIGTERM ハンドラによる
  graceful 解放を入れ、`create → delete → create` を reboot 無しで回せるようにした
  (`kanata-netd/main.swift:98-115`, `KanataPodShim.swift:538-557`)。
  ただしこれは「予約を確実に返す」対策であって「予約数を減らす」ものではない。

### 関連 ADR

- **ADR-0004**: 1 pod = 1 shim プロセス。VM を親 crash から守るための分離。本 ADR が集約する対象。
- **ADR-0008**: netd が network 所有 + shim へ serialization 配布。本 ADR がこの「プロセス跨ぎ共有」を見直す。
- **ADR-0021**: per-cluster プロセス化。本 ADR はその上に「予約をクラスタ単位に削減する」層を重ねる。

## Decision

### 案A 採用: VM を network 所有プロセスに集約する

macOS 26 の「network はプロセス所有」制約に逆らわず、**network を所有するプロセスが VM も抱える**。

- **per-cluster の 1 プロセスが network を 1 つ `vmnet_network_create` で作り、
  その同一 `vmnet_network_ref` に当該クラスタ全 pod の `VZVirtualMachine` /
  `NATNetworkInterface(reference:)` をぶら下げる。**
- 予約は **クラスタ単位 (K クラスタ = K 予約)** に激減する。
  `K * (7+N)` → `K`(統合案の場合。後述の別新設案では `2K`)。
- 各 pod は引き続き **独立 microVM**。失うのは「pod ごとに別 OS プロセス」の分離のみ。
- これは apple/container 本来のモデル(1 つの network manager プロセスが多数 VM をホスト)に沿う。

この「per-cluster の network 所有兼 VM ホストプロセス」を本 ADR では **pod-host** と呼ぶ。

### 重要な分岐: netd を pod-host に統合するか / 別新設するか

| | 統合案 (第一候補) | 別新設案 (案B) |
|---|---|---|
| 構成 | netd を廃止し、pod-host が `vmnet_network_create` を直接所有 | netd を残し、pod-host を別プロセスとして新設 |
| pod-host の network 取得 | `vmnet_network_create` を自分で呼ぶ | netd から blob を受けて `create_with_serialization` |
| 予約数 / クラスタ | **1** | 2 (netd 1 + pod-host が deserialize で 1) |
| `create_with_serialization` | **一切使わない** | 使う(予約が増える) |
| 既存資産 | netd / XPC blob 配布を捨てる | netd・NetdXPC をそのまま温存 |

**予約数最小は統合案** である。pod-host が `vmnet_network_create` で network を直接所有すれば、
`create_with_serialization` を一切使わずに済み、クラスタあたり予約 1 で同一 network に全 VM をぶら下げられる。
ADR-0008 のプロセス跨ぎ serialization 共有は、本来「VM を別プロセスに住まわせる」ための回避策だったので、
VM を network 所有プロセスに戻すなら不要になる。

したがって **第一候補は統合案 (netd 消滅、pod-host が `vmnet_network_create` 直接所有)** とする。

**実測で確定(spike-m23-vmnet-census、macOS 26 実機 2026-06-20。詳細 `docs/spikes/07-m23-vmnet-census.md`)**:

- 同時 `vmnet_network_create` の実上限 = **32**(33 個目で 1001=VMNET_FAILURE)。= 統合案での同時クラスタ数上限。
- 1 回の `vmnet_network_create` で得た**同一 ref を 3 つの `NATNetworkInterface(reference:)` に共有**して
  3 VM を起動 → 全 VM 起動・各 VM→gateway ping PASS・VM↔VM ping PASS(L2 共有維持)・起動前後の残予約が不変 →
  **3 VM でも予約は 1**(案A が技術的に成立)。pod 数に依らず予約は network 単位。
- 同一プロセス内 `create_with_serialization` は**予約を消費しない(0)**:同一 blob を 3 回 deserialize しても残予約不変。
  → 予約は「deserialize 回数」ではなく「プロセス × 別 network」に紐づく(別新設案 / 旧モデルの真因の裏取り)。

これにより「統合案 1 予約/クラスタ」は上限 32 に対し受け入れ基準(2 クラスタ同時)を**実測で満たす**
(理論上は最大 32 クラスタ相当の余裕、pod 数に依らず)。**実測ゲートは達成済み**であり、本実装に入れる。

### pod-host の定義とライフサイクル

run-node プロセス (`kanata run-node --cluster <name>`, launchd `io.kanata.kanata.<name>`) は、
既に PodController / PodRuntime (`PodRuntimeImpl`) / GatewayVM を内包している
(`KanataCommand.swift:591` `PodRuntimeImpl(...)`, `:724` `GatewayVM(...)`)。
shim は `PodRuntimeImpl` がこの同一プロセスから spawn しているだけで、責務の中心は既に run-node 側にある。

**本 ADR は run-node プロセス自身を pod-host に昇格させる** ことを軸にする:

- run-node が `vmnet_network_create` で network を 1 つ所有する(統合案)。
- `PodRuntimeImpl` が shim を spawn する代わりに、**プロセス内で `LinuxPod` を直接起動**する。
- netd ジョブ (`io.kanata.netd.<name>`) は統合により **廃止 or 縮退**する。
  - 廃止: pod-host が network を直接持つので netd プロセスは不要。launchd plist (`LaunchdManager.netdPlistContent`) と
    bootstrap (`bootstrapNetd`) を pod-host 起動に一本化する。`create_with_serialization` 経路と NetdXPC も削除候補。
  - 縮退: 互換のため netd を残すが network は所有させず、メタデータ配布のみに格下げ(原則は廃止を推す)。
- launchd は **1 クラスタ 1 ジョブ** (pod-host) になり、ADR-0021 の `io.kanata.netd.<name>` + `io.kanata.kanata.<name>`
  の 2 ジョブ構成は 1 ジョブに簡素化される(要 `LaunchdManager` / `Create/DeleteCluster` 改修)。

### 既存コンポーネントの移行

中核は **「1 pod = 1 shim プロセス」→「pod-host プロセス内の 1 pod インスタンス」** への置換である。
現状 `PodRuntimeImpl` は shim を spawn し、`KanataShimAPI` の gRPC over UDS
(`CreatePod` / `StopPod` / `Status` / `Statistics` / `Exec`) で通信している
(`PodRuntimeImpl.swift` 全体)。`bootVM`(`KanataPodShim.swift:575`)が VM 起動の実体である。

`PodRuntime` protocol (`PodRuntime.swift:109`) の境界は **維持できる見込み**。
`startPod` / `stopPod` / `getPodStatus` / `recoverPods` / `allocatePodIP` / `setExitCallback` /
`stopAllPods` は実装の内部(shim spawn か プロセス内起動か)を隠せる抽象になっている。
PodController 以上は無改修で済む見込み(要確認: `recoverPods` の意味論変化 — 後述)。

移行方式に 2 案ある:

| | gRPC 内製化 (プロセス内 Swift API) | loopback 維持 (UDS gRPC を残す) |
|---|---|---|
| `CreatePod` 等 | `bootVM` ロジックを `PodRuntimeImpl` 内の関数に取り込み、直接 `LinuxPod` を起動 | pod-host 内に gRPC サーバを残し、自分自身に UDS で接続 |
| 予約・プロセス削減 | **最大**(shim プロセスが消える) | プロセスは消えるが gRPC スタックは残る |
| shim ロジックの温存 | `KanataPodShim.swift` を関数として移植する作業が要る | `PodShimService` をほぼそのまま再利用できる |
| Exec stream 互換 | bidi streaming をプロセス内 async API で組み直す(`Exec` のブリッジ群を再実装) | `Exec` の bidi stream をそのまま温存できる |
| crash 分離 (ADR-0004) | pod ごとの OS プロセス分離は失う(VM 分離は維持) | 同上(loopback でもプロセスは 1 つ) |

**第一候補は gRPC 内製化** とする。予約・プロセス削減が本タスクの主目的であり、
loopback はプロセスを 1 つにしても gRPC スタックと UDS を残すため、簡素化の利得が薄い。
ただし `Exec` の bidi streaming(`KanataPodShim.swift:275-444` の Task A/B/C 構成)は移植が重いので、
**Exec だけ loopback を一時的に残す折衷**も実装段階の選択肢として許容する(要 PoC 検証)。

集約プロセス内で保つべき既存の振る舞い(いずれも現在 shim / `PodRuntimeImpl` が担保):

- **crash 再起動 / restartPolicy / backoff**: `triggerRestart` / `performRestart`
  (`PodRuntimeImpl.swift:1197-1394`)の「shim 停止 → 再 spawn」を「VM 停止 → 同一プロセス内で再起動」に置換する。
  CrashLoopBackOff の restartCount / backoff / lastState はそのまま維持できる。
- **exit code 伝播**: shim は `<socket>.exit` ファイルにコンテナ代表 exit code を書き、
  `PodRuntimeImpl.readShimExitCode` が読んでいる(`KanataPodShim.swift:560`, `PodRuntimeImpl.swift:1174`)。
  プロセス内では `waitContainer` の戻り値を直接保持できるので、ファイル経由を**メモリ内状態**に置換できる。
  ただし pod-host crash 後の復元用に永続化は残す判断もある(要確認)。
- **virtiofs 注入**: kanata-probe の `Mount.share`(`KanataPodShim.swift:739`)/ resolv.conf 注入
  (`injectResolvConf`) はプロセス内 `LinuxPod` 起動ロジックにそのまま移る。
- **per-pod IP 割当**: `PodRuntimeImpl.allocateIP`(`:747`)は既に pod-host 側 (`PodRuntimeImpl`) にあり、変更不要。
- **NATNetworkInterface 生成**: 現在は shim が blob を deserialize して `refBox.ref` で生成
  (`KanataPodShim.swift:702`)。統合案では pod-host が所有する `vmnet_network_ref` を
  全 pod の `NATNetworkInterface(reference:)` に直接渡す(deserialize 不要)。

### vmnet ライフサイクルと安全性

統合案では単一プロセスが **1 つの `vmnet_network_ref` と N 個の `NATNetworkInterface`** を持つ。

graceful 解放順序(M22 の netd / shim 方式を踏襲):

1. SIGTERM 受信 → `signal(SIGTERM, SIG_IGN)` で default disposition を無効化してから
   DispatchSource / `sigwait` でハンドラ起動(`kanata-netd/main.swift:98`, `KanataPodShim.swift:81`)。
2. 全 pod VM を `pod.stop()` で停止(VM → network の順序を厳守。interface を先に落とす)。
   `stopAllPods`(`PodRuntimeImpl.swift:392`)が既にこの並行停止を担う。
3. 最後に **`vmnet_network_ref` を 1 回だけ `CFRelease`**。
   - 統合案は ref が 1 つなので二重解放ガードは単純(`vmnetReleased` フラグ 1 個。`KanataPodShim.swift:131`)。
   - interface 側は ARC 管理。ref のみ `@_silgen_name("CFRelease")` で明示解放する。
4. **SIGKILL 厳禁**(リーク → 枯渇 → reboot)。pod-host は SIGKILL を受けないよう launchd の
   graceful stop に依存する。`stopAllPods` が SIGKILL を使わないのは既に担保済み(`PodRuntime.swift:148`)。

懸念(要設計): pod-host は多数 VM を抱えるため、SIGTERM から全 VM stop + ref 解放までの時間が
shim 1 個より長い。launchd の `ExitTimeOut` / grace を十分に取らないと SIGKILL に格上げされてリークする。
M22 の grace 設計を pod 数に応じてスケールさせる必要がある(要確認)。

### SPOF / 分離トレードオフ

- **SPOF**: pod-host が crash すると、そのクラスタの全 pod のネットワーク(と統合案では VM も)が消滅する。
  現状の netd SPOF(ADR-0008「kanata-netd が crash するとノード全 Pod のネットワークが消滅」)と
  **同等 or やや悪化**(VM も道連れになるため)。
- **pod ごとのプロセス分離の喪失**: ADR-0004 の「親 crash でも VM 生存」「pod ごとに別 OS プロセス」は失われる。
  ただし VM レベルの分離(各 pod が独立 microVM)は維持される。
- **許容理由**: apple/container が「1 network manager プロセスが多数 VM をホスト」モデルで本番出荷しており、
  上流実績がある。multi-cluster を可能にする利得がプロセス分離の喪失を上回ると判断する。
- 影響の局所化: pod-host は **per-cluster** なので、1 クラスタの pod-host crash が他クラスタに波及しない
  (ADR-0021 のプロセス分離はクラスタ間で維持される)。

## Consequences

### 正

- vmnet 予約消費が **VM 数 → network 単位(クラスタ単位)** に削減され、multi-cluster が成立する。
  統合案ならクラスタあたり予約 1。2 クラスタ同時 (dev/test) が受け入れ基準。
- launchd ジョブが 1 クラスタ 2 → 1(統合案)に簡素化される。netd / NetdXPC / `create_with_serialization`
  経路を削除でき、ADR-0008 の複雑な XPC blob 配布が不要になる。
- shim プロセス群が消え、UDS ソケット / PID ファイル / ready ファイルの管理(`PodRuntimeImpl` の spawn 周辺)が縮む。
- apple/container 本来のモデルに整合する。

### 負

- ADR-0004 の「pod ごと OS プロセス分離」「親 crash で VM 生存」を失う。pod-host が SPOF になる(クラスタ内)。
- pod-host crash 時の復元(`recoverPods`)の意味論が変わる。現状は「生存 shim に再接続」だが、
  統合案では VM が pod-host と運命を共にするため、crash 後は VM ごと再起動になる(要再設計)。
- 多数 VM を 1 プロセスが抱えるため、メモリ / EventLoop / graceful 停止時間が pod 数に比例して増える。
  SIGTERM → 全停止 → 解放のウィンドウ設計が新たなリスク。
- `Exec` の bidi streaming をプロセス内 API へ移す移植コストが高い(折衷で loopback 残しも可)。

### 検証ゲート(Done の定義)

1. **実測 spike (`spike-m23-vmnet-census`)** — **達成済み(2026-06-20、`docs/spikes/07-m23-vmnet-census.md`)**。
   同時 `vmnet_network_create` 上限 = **32**、1 ref を **3 VM** に共有して全起動・ping PASS・予約 = **1**、
   同一プロセス内 deserialize の予約消費 = **0**。統合案が 2 クラスタ同時を満たすことを定量確認した。
2. **2 クラスタ同時起動 e2e**(残): dev/test を同時に `create cluster` し、両 control plane Ready、
   `kubectl --context kanata-<name> get nodes/pods -A` が両方で正常、`vmnet 1001`(枯渇)が出ないこと。
3. **reboot 無し回帰**(残): `create → delete → create` を reboot 無しで連続実行できる(M22 回帰確認)。
4. **既存 e2e 緑**(残): M12〜M22(control plane 起動・cm/scheduler Running 含む)。

## Alternatives

### 案B: pod-host を別新設し netd を残置

pod-host を新プロセスとして立て、network は netd が `vmnet_network_create` で所有し続け、
pod-host が `create_with_serialization` で deserialize して VM をぶら下げる。

- 利点: netd / NetdXPC / ADR-0008 の資産をそのまま温存できる。移行が小さい。
- 欠点: `create_with_serialization` の予約が 1 つ残るため、クラスタあたり予約 **2**(netd + pod-host)。
  統合案の 2 倍で、同時クラスタ数上限が半分になる。本タスクの主目的(予約最小化)に劣る。
- 統合案の実装コスト(netd 廃止に伴う配線変更)が許容できない場合の保険として残す。**却下寄り**。

### 現状維持(1 pod = 1 shim)

- 却下。`K * (7+N)` の予約消費で multi-cluster が vmnet 上限に達する(本 ADR の動機そのもの)。
