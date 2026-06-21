# モジュール地図

`Sources/` 配下の各モジュールの責務・主要な型・依存関係を列挙する。
モジュール構成の一次情報は `Package.swift` のターゲット定義に基づく。

---

## 実行可能ターゲット

### `kanata`

**役割**: エージェント本体のエントリポイント。CLI フラグ解析・全コンポーネントの初期化・依存注入を担う。

**主要な型 / エントリポイント**

| ファイル | 内容 |
|---|---|
| `KanataCommand.swift` | `@main Kanata: AsyncParsableCommand` — CLI フラグ定義・全コンポーネント起動 |
| `BootEnvironment.swift` | ブート環境の検出・ランタイム条件確認 |
| `ClientCSRBootstrapper.swift` | bootstrap token → node client cert 取得フロー (ADR-0013) |
| `Version.swift` | `KanataVersion.current` — `--version` フラグに使用 |

**依存モジュール**: `KanataCore`, `NodeController`, `PodController`, `PodRuntime`, `KubeletServer`, `GatewayVM`, `StaticPodSource`, `ControlPlane`, `ClusterManager`

---

## ライブラリ

### `KanataCore`

**役割**: kanata が利用するコア型・ユーティリティ。ロギング初期化・設定・低レベル HTTP クライアントを含む。

**主要な型**

| 型 | 内容 |
|---|---|
| `KanataConfig` | エージェント全体の起動設定 (`nodeName`, `kubeconfigPath`, `kubeletPort`, `staticPodPath` 等) |
| `RawRestClient` | apiserver への生 HTTP/JSON アクセス。SwiftkubeModel の型モデルに縛られず raw JSON PUT が可能 |
| `PodLogIndex` | Pod UID → ログファイルパスのインデックス |
| `PortForwardIndex` | portforward セッション管理 |
| `ImageRefUtils` | OCI イメージ参照の正規化 |
| `NetworkUtils` | ホスト IP アドレス取得 |
| `bootstrapLogging()` | swift-log の初期化 |

**依存**: `Containerization`, `AsyncHTTPClient`, `SwiftkubeClient`, `Logging`

---

### `KanataShimAPI`

**役割**: `PodHost`(`PodShimService`) と `PodRuntime` の間の in-process IPC 契約。`shim.proto` の手書き Swift スタブを提供する。ループバック UDS gRPC 経由で使用される。

**主要な型**

| 型 | 内容 |
|---|---|
| `ShimMessages.swift` | proto メッセージ型 (`ShimV1_CreatePodRequest` 等) |
| `ShimService.swift` | `PodShim` gRPC サービスの型定義 |
| `shim.proto` | IPC プロトコル仕様 (参照用) |

サービス RPC: `CreatePod`, `Status`, `StopPod`, `Exec` (bidi streaming), `Statistics`。

**依存**: `GRPCCore`, `GRPCProtobuf`

---

### `VmnetSupport`

**役割**: vmnet framework の `VmnetNetwork` 所有を in-process で管理するライブラリ。
vmnet ネットワーク所有権は `kanata` プロセス内に直接持ち、外部デーモン不要 (M23 Stage A)。

**主要な型**

| 型 | 内容 |
|---|---|
| `VmnetNetworkOwner` | `VmnetNetwork` のライフサイクル管理 |

**依存**: `vmnet` (リンカフレームワーク)

---

### `PodHost`

**役割**: Pod 1 つにつき 1 つの `PodShimService` を in-process で管理するライブラリ。
`VZVirtualMachine`・`VmnetNetwork`・`LinuxPod` はこのモジュールが所有する。
ソケットパス: `/tmp/kanata-shim-<pod-uid>.sock` (ループバック UDS gRPC)。

**主要な型**

| 型 | 内容 |
|---|---|
| `PodShimService` | `PodShim` gRPC サービス実装 (`CreatePod`, `Status`, `StopPod`, `Exec`, `Statistics`) |
| `CRILogWriter` | CRI ログ形式 (`<ts> <stream> <flags> <msg>`) でコンテナログを書き出す |

**依存**: `KanataCore`, `KanataShimAPI`, `VmnetSupport`, `Containerization`, `ContainerizationOCI`, `ContainerizationExtras`, `GRPCCore`

---

### `NodeController`

**役割**: Kubernetes Node オブジェクトの登録・Lease 更新・NodeStatus PUT を担う。
マルチノード構成では `NodeDescriptor` ごとに N インスタンス起動する (ADR-0023)。
各インスタンスは自ノードの `nodeName` / `kubeletPort` / `gatewayIP` / role ラベルを保持する。

**主要な型**

| 型 | 内容 |
|---|---|
| `NodeController` | Node 登録ループ・Lease heartbeat。`K8sNodeClient` / `K8sLeaseClient` プロトコルで抽象化されテスタブル |
| `K8sNodeClient` | `getNode` / `createNode` プロトコル (本番: `KubernetesClient` adapter) |
| `K8sLeaseClient` | `getLease` / `createLease` / `updateLease` プロトコル |

NodeStatus の raw JSON PUT は `RawRestClient` 経由で行う
(SwiftkubeModel が `declaredFeatures` フィールドを持たないため)。

**依存**: `KanataCore`, `SwiftkubeClient`, `SwiftkubeModel`, `Logging`

---

### `PodController`

**役割**: apiserver から Pod watch イベントを受け取り、`PodRuntime` への起動・削除指示・Pod status 更新・Kubernetes Event 発行を管理する。
マルチノード構成では `NodeDescriptor` ごとに N インスタンス起動し、`spec.nodeName` でフィルタリングする。
各インスタンスは `startPod` 時に自ノードの `NodeNetworkContext`(`gatewayIP`, `gatewayUID`)を
`PodRuntime` に渡し、pod の default route と gateway 紐付けを設定する (ADR-0023 D-5)。

**主要な型**

| 型 | 内容 |
|---|---|
| `PodController` | メイン actor。ワークキュー駆動で reconcile を実行 |
| `PodInformer` | apiserver の Pod watch stream をラップし `ADDED/MODIFIED/DELETED` を供給 |
| `ProbeRunner` | liveness / readiness / startup probe の実行 |
| `Resolver` | Pod の DNS 解決 (resolv.conf 生成) |
| `TokenManager` | ServiceAccount トークンのローテーション管理 |

`StaticPodEventSource` に適合するソース (= `StaticPodSource`) を DI で受け取り、
apiserver watch と同一のワークキューで処理する。

**依存**: `KanataCore`, `PodRuntime`, `StaticPodSource`, `SwiftkubeClient`, `SwiftkubeModel`, `Logging`

---

### `PodRuntime`

**役割**: Pod VM のライフサイクル管理。in-process `PodHost` の起動・ループバック gRPC 接続・IP 割当・recover を担う。

**主要な型**

| 型 | 内容 |
|---|---|
| `PodRuntime` | プロトコル: `startPod`, `stopPod`, `statusPod`, `execInPod`, `statistics` 等 |
| `PodRuntimeImpl` | 実装 actor。`PodHost` 起動・ループバック UDS gRPC client・IP プール管理 |
| `PodRuntimeImpl+ExecRunner` | exec streaming の実装 |
| `PodRuntimeImpl+PortForwardIndex` | portforward セッションのインデックス管理 |

起動時に孤立ソケット/PID ファイルの検出・掃除も実行する。
`recoverPods` で kanata 再起動後に既存 in-process shim サービスに再接続する。

**依存**: `KanataCore`, `KanataShimAPI`, `PodHost`, `VmnetSupport`, `Containerization`, `GRPCCore`, `GRPCNIOTransportHTTP2`, `GRPCProtobuf`, `Logging`

---

### `KubeletServer`

**役割**: kubelet 互換 HTTPS サーバ。apiserver・`kubectl` からの接続を受け付ける。
マルチノード構成では `NodeDescriptor` ごとに N インスタンスをそれぞれ別ポートで listen する (ADR-0023)。
serving 証明書の SAN には全ノードの名前が含まれる (ADR-0023 N-12)。

**主要な型**

| 型 | 内容 |
|---|---|
| `KubeletServer` | Hummingbird ベースの HTTPS server actor。ルーティング・TLS 設定を管理 |
| `KubeletServerConfig` | バインドアドレス・ポート・証明書 IP 等の設定 |
| `CSRManager` | kubelet-serving CSR の提出・取得・ローテーション |
| `ServingCertHolder` | TLS serving 証明書のホットスワップ管理 |
| `PeerCertCaptureTLSChannel` / `PeerCertCaptureHandler` | mTLS peer cert のキャプチャ (ADR-0013 壁#7〜#9) |
| `SubjectAccessReviewer` | exec/logs の認可確認 (SAR 経由、resource=`nodes/proxy`) |
| `TokenAuthenticator` | Bearer token 認証 (TokenReview API) |
| `AttachBridge` / `PortForwardBridge` | attach / portforward の WebSocket ↔ shim 接続ブリッジ |
| `WebSocketCodec` | `v5.channel.k8s.io` WebSocket コーデック |
| `SPDYFramer` | SPDY 非対応の stub (接続拒否用) |
| `LogReader` | CRI ログファイルの読み出し (follow モード対応) |

**依存**: `KanataCore`, `Hummingbird`, `HummingbirdTLS`, `HummingbirdWebSocket`, `NIOExtras`, `Logging`

---

### `GatewayVM`

**役割**: ゲートウェイ VM の管理と、Service/DNS の制御面を提供する。
マルチノード構成では各ノードが独立した `GatewayVM` インスタンスを持つ (ADR-0023)。

**主要な型**

| 型 | 内容 |
|---|---|
| `GatewayControl` | プロトコル: `ensureRunning`, `applyNftRuleset`, `applyDNSZone` |
| `GatewayVM` | `GatewayControl` 実装 actor。ゲートウェイ擬似 Pod の shim を管理。UID・IP・socket はノードごとに独立 |
| `ServiceInformer` | apiserver から Service watch を行うインフォーマー |
| `EndpointSliceInformer` | apiserver から EndpointSlice watch を行うインフォーマー |
| `ServiceProxyController` | Service / EndpointSlice の変化を受け、`ProxyReconciler` / `DnsZoneReconciler` で N 個の GatewayVM へ fan-out |
| `ProxyReconciler` | nft ルールセットを生成し `GatewayControl.applyNftRuleset` で適用 |
| `DnsZoneReconciler` | hosts ファイル形式の DNS ゾーンを生成し `GatewayControl.applyDNSZone` で適用 |
| `RawEndpointSlice` | SwiftkubeModel に存在しない EndpointSlice フィールドを生 JSON でパース |
| `ResourceMetrics` | ゲートウェイ VM のリソース使用量メトリクス |

ゲートウェイ擬似 Pod の UID は単ノード時 `"kanata-gateway"`、マルチノード時 `"kanata-gateway-<nodeName>"`。
Pod IP はノードごとに `podSubnet.5` / `.6` / `.7` … が割り当てられる。
gateway VM 自身の default route は `podSubnet.1`(vmnet host bridge)を向く。
通常 pod の default route は自ノードの GatewayVM IP を向き、GatewayVM が internet への masquerade を担う。

**依存**: `KanataCore`, `KanataShimAPI`, `PodRuntime`, `Containerization`, `SwiftkubeModel`, `GRPCCore`, `GRPCNIOTransportHTTP2`, `Logging`

---

### `StaticPodSource`

**役割**: static pod manifest ディレクトリを監視し、`PodController` に `StaticPodEvent` を供給する。

**主要な型**

| 型 | 内容 |
|---|---|
| `StaticPodEventSource` | プロトコル: `var events: AsyncStream<StaticPodEvent>` |
| `StaticPodSource` | `StaticPodEventSource` 実装。DispatchSource + 20s ポーリングでディレクトリを監視 |
| `StaticPodEvent` | `.upserted(core.v1.Pod)` / `.removed(uid:)` |

manifest の SHA-256 から安定 UID を生成する。`kanata.io/static-pod-ip` アノテーションで
固定 IP を受け取る (ADR-0014 案 B)。apiserver 利用可能時は mirror pod を best-effort で POST する。

**依存**: `KanataCore`, `SwiftkubeModel`, `Logging`, `Yams`

---

### `ControlPlane`

**役割**: CP static pod manifest を Resource Bundle として埋め込み、起動時に実パラメータでレンダリング・書き出す。

**主要な型**

| 型 | 内容 |
|---|---|
| `ControlPlaneStaticPods` | `materialize(into:parameters:logger:)` で manifest を `destDir` へ書き出す |
| `ControlPlaneStaticPods.Parameters` | `apiserverIP`, `etcdIP`, `pkiDir`, `k8sVersion`, `etcdVersion`, `coreDNSIP`, `coreDNSConfigDir`, `coreDNSVersion` |
| `render(template:parameters:)` | `{{TOKEN}}` 置換の純関数。テスト可能 |

埋め込みリソース: `Sources/ControlPlane/Resources/control-plane/*.yaml` (etcd / kube-apiserver / kube-controller-manager / kube-scheduler)。

詳細: [../adr/0014-static-pods-and-self-hosted-control-plane.md](../adr/0014-static-pods-and-self-hosted-control-plane.md)

**依存**: `Logging`

---

### `ClusterManager`

**役割**: クラスタごとのパス・メタデータを一元管理する。ADR-0021 の F-0 (per-cluster パス設計)。
クラスタ名ごとに独立した設定ディレクトリ・ソケットパス・ポートを導出する唯一のソース。

**主要な型**

| 型 | 内容 |
|---|---|
| `ClusterManager` | クラスタの作成・削除・列挙 |
| `ClusterPaths` | クラスタ名から全パスを導出する値型 |
| `ClusterDescriptor` | クラスタの永続メタデータ。`nodes: [NodeDescriptor]` でマルチノード構成を保持 |
| `NodeDescriptor` | ノード 1 件の識別情報(`name`, `role`, `kubeletPort`, `gatewayIP`) |
| `NodeRole` | `.controlPlane` / `.worker` |
| `ClusterConfigParser` | kind 互換 YAML (`kind: Cluster`, `nodes[].role`) をパース。未知キーは警告して無視 |
| `ClusterConfig` | パース結果の値型(`hasControlPlane: Bool`, `workerCount: Int`) |

`ClusterDescriptor` は後方互換デコードを持ち、`nodes` フィールドが無い旧 JSON は
ホストノード 1 件の `NodeDescriptor` を自動補完する。

**依存**: `ControlPlane`, `KanataCore`, `Logging`, `Yams`

---

## スパイク (`spikes/`)

実証実験コード。ADR 採択後は削除予定 (ADR-0007)。

| ターゲット | 内容 |
|---|---|
| `spike-two-shim` | 2 shim 間通信の実証 (現役: `Sources/spikes/spike-two-shim/`) |
| `spike-m23-vmnet-census` | M23 vmnet 予約モデル実測 (現役: `Sources/spikes/spike-m23-vmnet-census/`) |

以前実施した初期スパイク (spike-s1〜s5, spike-xpc-gate) は ADR 採択後に削除済み。
各スパイクの結果は `docs/spikes/` に記録されている。
