# 00 — API サーベイ: apple/containerization / SwiftkubeClient / K8s 1.36 ストリーミング

- 調査日: 2026-06-12
- 対象: containerization 0.33.4(タグ清読)、SwiftkubeClient 0.26.0(ソース精読)、Kubernetes 1.36 / KEP-4006
- 凡例: ✅=ソース/ドキュメントで確認済み、⚠️=未検証(スパイクで解消)

## 1. apple/containerization

### 1.1 ツールチェーン要件

| 項目 | 内容 |
|---|---|
| 最新タグ | 0.33.4(2026-06-03)。リリースにバイナリアセットなし |
| swift-tools-version | **6.2**(0.2.0 以降の全タグ)。Swift 6.1 対応タグは存在しない |
| 必要環境 | README 明記: **macOS 26 + Xcode 26**。vmnet 系 API は `@available(macOS 26)` |
| `.swift-version` | 6.3.0(vminitd クロスコンパイルは Static Linux SDK 6.3.0) |

→ **Xcode 26(Swift 6.2+)が必須**。containerization は `.exact("0.33.4")` でピン(experimental API のため)。

### 1.2 VM ライフサイクル

- `VirtualMachineManager.create(config:) -> VirtualMachineInstance`(`Sources/Containerization/VirtualMachineManager.swift`)
- 具象: `VZVirtualMachineManager(kernel:initialFilesystem:rosetta:nestedVirtualization:...)`
- `VMConfiguration`: `cpus`(default 4)、`memoryInBytes`(default 1GiB)、`interfaces`、`mountsByID`、`bootLog`
- `VirtualMachineInstance`: `start()/stop()/pause()/resume()`、`dialAgent() -> Agent`、`dial(port:) -> FileHandle`(vsock)、`hotplug` 系
- **カーネルは同梱されない**。入手手段:
  - Kata prebuilt: `kata-static-3.17.0-arm64.tar.xz` → `opt/kata/share/kata-containers/vmlinux.container`(upstream `make fetch-default-kernel` と同じ)
  - `KernelImage`(OCI artifact、mediaType `application/vnd.apple.containerization.kernel`)
- **initfs(vminitd 入り ext4)**: ✅ `ghcr.io/apple/containerization/vminit:0.33.4`(linux/arm64)が公開済み → `InitImage.initBlock(at:for:) -> Mount` で initfs 化。Static Linux SDK ビルドは不要。**vminit イメージタグはパッケージバージョンと一致必須**(vminitd gRPC API がバージョン結合)

### 1.3 1 VM 複数コンテナ — `LinuxPod`(experimental)

`Sources/Containerization/LinuxPod.swift`。「1 VM 内で複数 Linux コンテナを管理。各コンテナは独自 rootfs + プロセス、VM リソースは共有」。

```swift
LinuxPod(id, vmm:, configuration:)        // cpus / memoryInBytes / interfaces /
                                           // shareProcessNamespace / hostname / dns / hosts / volumes
addContainer(id, rootfs: Mount) { config } // ContainerConfiguration: process / cpus / memoryInBytes(cgroup)
                                           // mounts / dns / hosts / sysctl / useInit
create()                                   // VM ブート + 全 rootfs マウント
startContainer / stopContainer / killContainer(signal:) / waitContainer -> ExitStatus
execInContainer(id, processID:, configuration:) -> LinuxProcess
statistics() -> [ContainerStatistics]
dialVsock(port:) / withVirtualMachineInstance { }
```

- `shareProcessNamespace = true` で pause コンテナ(`vminitd pause`)を spawn し他コンテナが PID ns に join — K8s の Pod モデルそのもの
- 各コンテナの rootfs は個別の virtio-blk ext4(`/dev/vdX`、ゲスト `/run/container/<id>/rootfs`)
- ⚠️ **`create()` 後の `addContainer` は HotplugProvider 必須だが in-repo 実装なし** → 全コンテナを create 前に登録(S1)
- ⚠️ stopContainer 後の再 startContainer 可否は未検証 → **restartPolicy 実装方式を左右する最重要未知数**(S1)

### 1.4 vminitd gRPC(ゲスト内制御)

- vsock port **1024**、サービス `Com_Apple_Containerization_Sandbox_V3_SandboxContext`(`Sources/Containerization/SandboxContext/SandboxContext.proto`)
- RPC: `CreateProcess(OCI Spec JSON)/StartProcess/KillProcess/WaitProcess(unary blocking)/ResizeProcess/CloseProcessStdin`、`Mount/Umount/Mkdir/WriteFile/Copy/Stat`、`Sysctl`、`IpLinkSet/IpAddrAdd/IpRouteAddLink/IpRouteAddDefault/ConfigureDns/ConfigureHosts`、`ProxyVsock`、`SetTime/Sync/Kill`
- stdio はホストが割り当てる vsock ポート(0x1000_0000〜)でストリーム
- exit イベントストリームは無い(`WaitProcess` ブロッキングのみ)→ restart 監視はコンテナごとに 1 task で `wait()`

### 1.5 ネットワーク

- `Interface` protocol: `ipv4Address: CIDRv4`、`ipv4Gateway`、`macAddress`(カスタム可)、`mtu`
- **`VmnetNetwork`**(macOS 26): `vmnet_network_create` + `VMNET_SHARED_MODE`(NAT)、カスタムサブネット可、**DHCP 無効・ホスト側 IP アロケータ**(`createInterface()` が次の空き IP を返す)
- 同一 `VmnetNetwork` 上の全 VM は同一 L2 セグメント → **VM 間疎通は成立する設計**
- ゲスト側 IP 設定は vminitd RPC で push(eth0, eth1, ... の順。最初の interface がデフォルトルート)
- 複数 NIC / カスタム MAC 可
- ⚠️ ルータ VM(フォワード済みフレーム)を vmnet が通すかは未検証 — **ゲートウェイ設計の存立リスク**(S2)
- ⚠️ プロセスを跨いだ VmnetNetwork 共有(デーモンが作った網に shim の VM が乗れるか)は未検証(S4 ストレッチ/M1)

### 1.6 イメージ管理

- `ImageStore`(actor): `pull/push/get/list/delete/tag/getInitImage`。既定キャッシュ `~/Library/Application Support/com.apple.containerization`、`ImageStore(path:)` でカスタム可
- `EXT4Unpacker.unpack(image:for:at:) -> Mount`: OCI レイヤを純 Swift ext4 writer で直接ブロックイメージ化(loopback 不要)
- virtiofs: `Mount.share(source:destination:options:)`、`"ro"` オプションで読み取り専用。ゲスト `/run/virtiofs/<tag>` 経由で bind mount

### 1.7 署名 / 権限

- 必要 entitlement: **`com.apple.security.virtualization`** のみ(upstream `signing/vz.entitlements`)。ad-hoc 署名(`codesign --sign -`)で integration テストが vmnet を使っている → macOS 26 の新 vmnet API は root 不要・`com.apple.vm.networking` 不要の見込み
- ⚠️ 本機での無権限動作は S1 Phase 2 で確認

### 1.8 状態の所在(シム方式の根拠)

- **VM は生成プロセス内に住む**(Virtualization.framework)。プロセス死 = VM 死。列挙・再接続 API なし
- → デーモン再起動を Pod が生き残るには **Pod VM ごとのシム(supervisor)プロセス**が必要(apple/container と同じ構造)。kanata ↔ shim は UDS 上の gRPC(S4)

## 2. SwiftkubeClient 0.26.0 能力マトリクス

| 機能 | 状態 |
|---|---|
| Swift 対応 | ✅ tools 5.9、swiftLanguageVersions [5, 6]。CI は 5.10/6.0/6.1+nightly。⚠️ 6.2 ツールチェーンでのビルドは W0 で確認 |
| watch + fieldSelector | ✅ `.fieldSelector(.eq(["spec.nodeName": node]))`。resourceVersion は自動引き継ぎ再接続(RetryStrategy) |
| bookmark / 410 Gone | ❌ なし。ERROR イベントはデコード失敗で throw → **informer(キャッシュ+relist+410 処理)は自前実装**(仕様どおり) |
| status サブリソース | ✅ `updateStatus`(**PUT 全置換**)。❌ PATCH 全種非対応 → **PUT + conflict リトライ**で設計 |
| Lease (coordination.k8s.io/v1) | ✅ generic CRUD |
| CSR (certificates.k8s.io/v1) | ✅ create / get(`.status.certificate` 読み出し) |
| TokenRequest | ⚠️ `authenticationV1.tokenRequests` は GVR が壊れていて使用不可。`client.for(gvr:)` に `serviceaccounts/<name>/token` を渡すハック、または raw HTTP(M3 でスパイク) |
| Event (core/v1) | ✅ create 可 |
| kubeconfig 認証 | ✅ client cert / token / tokenFile / exec plugin(token のみ)。❌ auth-provider |

## 3. Kubernetes 1.36 ストリーミング(KEP-4006)

- K8s 1.31–1.35: apiserver は client の WebSocket を終端し、**kubelet へは SPDY/3.1 で接続**(StreamTranslator)。WebSocket-only kubelet は不成立
- ✅ **K8s 1.36(2026-04-22 リリース)で Phase 2 `ExtendWebSocketsToKubelet` が Beta・デフォルト有効**(依存する `NodeDeclaredFeatures` も Beta・デフォルト有効)
- 仕組み: kubelet が `Node.status.declaredFeatures` に `"ExtendWebSocketsToKubelet"` を宣言 → apiserver の exec/attach/portforward ハンドラがフィールドを見て **WebSocket パススルー**で kubelet に接続。未宣言なら SPDY フォールバック
- → kanata は最小 K8s **1.36+**、`v5.channel.k8s.io` のみ実装(SPDY なし)。S3 で実証
- kind: ✅ v0.32.0 が `kindest/node:v1.36.1` を既定提供。kubeadm パッチは v1beta4
- ⚠️ `declaredFeatures` の正確なフィールド形状は実クラスタで `kubectl explain` 確認(S3)
- ⚠️ kubeadm 既定で apiserver に `--kubelet-certificate-authority` が無い(自己署名 serving 証明書で可)ことを kind 実機で確認(S3)

### v5.channel.k8s.io プロトコル要点

- binary frame、先頭 1 バイト = チャネル: 0=stdin / 1=stdout / 2=stderr / 3=error / 4=resize / **255=StreamClose**(v5 新規。ペイロード 1 バイト=閉じたチャネル ID。stdin EOF の half-close 通知)
- ch3: `metav1.Status` JSON。成功 `{"metadata":{},"status":"Success"}`、非ゼロ終了 `{"status":"Failure","reason":"NonZeroExitCode","details":{"causes":[{"reason":"ExitCode","message":"<code>"}]}}`
- ch4: `{"Width":<w>,"Height":<h>}`(大文字、uint16)
- kubectl は subprotocol `v5.channel.k8s.io` のみ要求(失敗時は SPDY ベースの FallbackExecutor)

### logs / メトリクス

- `/containerLogs/{ns}/{pod}/{container}`: query = `follow/previous/timestamps/sinceSeconds/sinceTime/tailLines/limitBytes`、レスポンスは text/plain chunked(follow 時は flush し続ける)
- **metrics-server ≥0.6 は `/stats/summary` でなく `GET :10250/metrics/resource`(Prometheus 形式)をスクレイプ**。読むのは 5 メトリクスのみ: `node_cpu_usage_seconds_total` / `node_memory_working_set_bytes` / `container_cpu_usage_seconds_total` / `container_memory_working_set_bytes` / `container_start_time_seconds`(各行に ms タイムスタンプ必須)→ `kubectl top` には `/metrics/resource` を実装(M8)

### kubelet-serving CSR(M1)

- `signerName: kubernetes.io/kubelet-serving`、usages `["digital signature","server auth"]`、CN=`system:node:<name>`、O=`system:nodes`、SAN は DNS/IP のみ・最低 1 つ
- kube-controller-manager は **自動承認しない** → kind では `kubectl certificate approve` をスクリプト化(or kubelet-csr-approver 導入)

## 4. 未検証事項レジスタ

| # | 内容 | 解消先 |
|---|---|---|
| 1 | entitlement のみ・無権限で vmnet が動くか | ✅ S1 Phase 2 で解消: root 不要で動作。Mac から VM IP へ curl 成功(01-linuxpod.md) |
| 2 | vmnet がルータ VM のフォワード済みフレームを通すか(**存立リスク**) | ✅ S2 で解消: vmnet は src IP チェックなし(D1/D2 で実証)。Test A PASS(nginx 200 OK)。ADR-0005 Accepted(02-gateway.md) |
| 3 | プロセス跨ぎの VmnetNetwork 共有 | **未検証 — M1 送り**: 別プロセス shim 2 つが同一 VmnetNetwork に参加できるかは S4 時間内に未実施。Pod 間通信の実装方式を左右する。ADR-0004 の「未解決事項」参照 |
| 4 | `Node.status.declaredFeatures` の実フィールド形状 | ✅ S3 セットアップで解消: `[]string`。`kubectl explain` で確認(03-websocket-exec.md) |
| 5 | kind の apiserver が `--kubelet-certificate-authority` 未設定か | ✅ S3 セットアップで解消: 未設定を確認。自己署名証明書で可(03-websocket-exec.md) |
| 6 | kind コンテナ → Mac :10250 の到達性(Docker 実装依存) | ✅ S3 セットアップで解消: Mac IP(192.168.1.33)へ Connection refused(2ms)= TCP 到達OK。host.docker.internal は IPv6 のみ解決のため Mac 実 IP を使うこと(03-websocket-exec.md) |
| 7 | LinuxPod のコンテナ stop→再 start 可否 | ✅ S1 で解消: **不可**(`must be in created state` で拒否、再起動 API なし)。M0-M5 は VM 再起動(代替 A)、M6 で代替 B を評価(ADR-0006、01-linuxpod.md) |
| 8 | `Interface` で非ホストゲートウェイ/追加ルートを宣言できるか(不可なら exec `ip route`) | ✅ S2 で解消: vminitd の `IpRouteAddDefault` RPC でデフォルトルートを push できる。Pod VM のデフォルトルートを gateway に向ける必須条件を実装可能(02-gateway.md、ADR-0005) |
| 9 | SwiftkubeClient 0.26.0 が Swift 6.2 でビルドできるか | ✅ W0/S3 で解消: CLT 26.5(Swift 6.3.2)でビルド成功 |
| 10 | mise レジストリ名(kind/kubectl/protoc)、grpc-swift-protobuf プラグインの protoc 探索 | ✅ W0 で解消: `.mise.toml` に kind/kubectl 設定済み |
| 11 | `.macOS(.v26)` リテラルの SDK 提供有無(文字列 `"26.0"` が安全側) | ✅ W0 で解消: CLT 26.5 で `.v26` が利用可能。ADR-0001 に記録 |

## 5. 出典

- [containerization 0.33.4](https://github.com/apple/containerization/tree/0.33.4) / [vminit イメージ](https://github.com/apple/containerization/pkgs/container/containerization%2Fvminit)
- [KEP-4006](https://github.com/kubernetes/enhancements/tree/master/keps/sig-api-machinery/4006-transition-spdy-to-websockets) / [K8s 1.36 リリース](https://kubernetes.io/releases/1.36/) / [kind v0.32.0](https://github.com/kubernetes-sigs/kind/releases/tag/v0.32.0)
- [SwiftkubeClient 0.26.0](https://github.com/swiftkube/client/tree/0.26.0)
- k8s release-1.31/1.36: `apimachinery/util/remotecommand/constants.go`、`apiserver/util/proxy/streamtranslator.go`、`pkg/registry/core/pod/rest/subresources.go`
- [metrics-server scraper](https://github.com/kubernetes-sigs/metrics-server/blob/master/pkg/scraper/client/resource/client.go)
