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

**依存モジュール**: `KanataCore`, `NetdXPC`, `NodeController`, `PodController`, `PodRuntime`, `KubeletServer`, `GatewayVM`, `StaticPodSource`, `ControlPlane`

---

### `kanata-pod-shim`

**役割**: Pod 1 つにつき 1 プロセスが起動するシムプロセス。kanata 本体がクラッシュしても Pod VM を生かし続ける (ADR-0004)。

**主要な型 / エントリポイント**

| ファイル | 内容 |
|---|---|
| `main.swift` | エントリポイント。CLI フラグ解析・shim サービス起動 |
| `KanataPodShim.swift` | shim actor 本体。VM ライフサイクル管理 |
| `ShimService.swift` | `PodShim` gRPC サービス実装 (`CreatePod`, `Status`, `StopPod`, `Exec`, `Statistics`) |
| `CRILogWriter.swift` | CRI ログ形式 (`<ts> <stream> <flags> <msg>`) でコンテナログを書き出す |

`VZVirtualMachine`・`VmnetNetwork`・`LinuxPod` はすべてこのプロセスが所有する。
ソケットパス: `/tmp/kanata-shim-<pod-uid>.sock`。

**依存モジュール**: `KanataCore`, `KanataShimAPI`, `NetdXPC`, `Containerization`, `ContainerizationOCI`, `ContainerizationExtras`

---

### `kanata-netd`

**役割**: vmnet の `VmnetNetwork` を所有する特権デーモン。vmnet framework は呼び出しプロセスが持ち続ける必要があるため、独立プロセスとして常駐する。

**主要な型 / エントリポイント**

| ファイル | 内容 |
|---|---|
| `main.swift` | エントリポイント。XPC Mach service `io.kanata.netd` を公開 |

XPC `getNetworkBlob` ルートに応答し、`vmnet_network_copy_serialization` の生 `xpc_object_t` を返す。
レスポンスには vmnet が実際に払い出した subnet と mask も含まれる (M14 subnet 自動整合)。

**依存モジュール**: `NetdXPC`

---

## ライブラリ

### `KanataCore`

**役割**: kanata / kanata-pod-shim が共有するコア型・ユーティリティ。ロギング初期化・設定・低レベル HTTP クライアントを含む。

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

**役割**: kanata ↔ kanata-pod-shim の IPC 契約。`shim.proto` の手書き Swift スタブを提供する。

**主要な型**

| 型 | 内容 |
|---|---|
| `ShimMessages.swift` | proto メッセージ型 (`ShimV1_CreatePodRequest` 等) |
| `ShimService.swift` | `PodShim` gRPC サービスの型定義 |
| `shim.proto` | IPC プロトコル仕様 (参照用) |

サービス RPC: `CreatePod`, `Status`, `StopPod`, `Exec` (bidi streaming), `Statistics`。

**依存**: `GRPCCore`, `GRPCProtobuf`

---

### `NetdXPC`

**役割**: `kanata-netd` と `kanata-pod-shim` の間の XPC プロトコル定数を定義する軽量ライブラリ。

**主要な定数**

| 定数 | 内容 |
|---|---|
| `netdServiceName` | `"io.kanata.netd"` — Mach service 名 |
| `netdRouteKey` / `netdRouteGetBlob` | XPC メッセージのルートキー |
| `netdBlobKey` | ネットワーク blob のキー |
| `netdSubnetKey` / `netdMaskKey` | vmnet 実 subnet / mask のキー |

**依存**: `Logging`

---

### `NodeController`

**役割**: Kubernetes Node オブジェクトの登録・Lease 更新・NodeStatus PUT を担う。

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

**役割**: Pod VM のライフサイクル管理。shim の spawn・gRPC 接続・IP 割当・recover を担う。

**主要な型**

| 型 | 内容 |
|---|---|
| `PodRuntime` | プロトコル: `startPod`, `stopPod`, `statusPod`, `execInPod`, `statistics` 等 |
| `PodRuntimeImpl` | 実装 actor。shim spawn・UDS gRPC client・IP プール管理 |
| `PodRuntimeImpl+ExecRunner` | exec streaming の実装 |
| `PodRuntimeImpl+PortForwardIndex` | portforward セッションのインデックス管理 |

orphan shim の検出・掃除 (`PIDファイル + kill(pid,0)`) も `PodRuntimeImpl` が起動時に実行する。
`recoverPods` で kanata 再起動後に既存 shim に再接続する。

**依存**: `KanataCore`, `KanataShimAPI`, `Containerization`, `GRPCCore`, `GRPCNIOTransportHTTP2`, `GRPCProtobuf`, `Logging`

---

### `KubeletServer`

**役割**: kubelet 互換 HTTPS サーバ。apiserver・`kubectl` からの接続を受け付ける。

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

**主要な型**

| 型 | 内容 |
|---|---|
| `GatewayControl` | プロトコル: `ensureRunning`, `applyNftRuleset`, `applyDNSZone` |
| `GatewayVM` | `GatewayControl` 実装 actor。ゲートウェイ擬似 Pod の shim を管理 |
| `ServiceInformer` | apiserver から Service watch を行うインフォーマー |
| `EndpointSliceInformer` | apiserver から EndpointSlice watch を行うインフォーマー |
| `ServiceProxyController` | Service / EndpointSlice の変化を `ProxyReconciler` / `DnsZoneReconciler` に通知 |
| `ProxyReconciler` | nft ルールセットを生成し `GatewayControl.applyNftRuleset` で適用 |
| `DnsZoneReconciler` | hosts ファイル形式の DNS ゾーンを生成し `GatewayControl.applyDNSZone` で適用 |
| `RawEndpointSlice` | SwiftkubeModel に存在しない EndpointSlice フィールドを生 JSON でパース |
| `ResourceMetrics` | ゲートウェイ VM のリソース使用量メトリクス |

ゲートウェイ擬似 Pod の UID は `"kanata-gateway"` (固定)、Pod IP は `podSubnet.1`。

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

## スパイク (`spikes/`)

M0 で実施した実証実験コード。ADR 採択後は削除予定 (ADR-0007)。

| ターゲット | 内容 |
|---|---|
| `spike-s1-pod` | LinuxPod / OCI イメージ起動の基礎実証 |
| `spike-s3-exec-server` | WebSocket exec の基礎実証 |
| `spike-s4-parent` / `spike-s4-shim` | シムプロセス liveness の実証 (ADR-0004 の根拠) |
| `spike-s5-proc-a/b/net` | クロスプロセス vmnet 共有の実証 (ADR-0008 の根拠) |
| `spike-xpc-gate` | XPC 経由の vmnet blob 転送実証 |
| `spike-two-shim` | 2 shim 間通信の実証 |

各スパイクの結果は `docs/spikes/` に記録されている。
