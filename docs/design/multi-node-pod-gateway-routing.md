# pod → 自ノード GatewayVM へのルーティング詳細設計 (N-0)

- 作成: 2026-06-20
- 対象: ADR-0023 D-5「pod → gateway 紐付け」の具体機構
- 関連タスク: N-4 / N-7 / N-10

---

## 1. 現状分析(実コードによる証明)

### 1.1 NATNetworkInterface.ipv4Gateway がゲスト default route になる

`containerization` ライブラリの `VirtualMachineAgent+Interface.swift:79-83` を直接確認した:

```swift
// VirtualMachineAgent+Interface.swift:79-82
try await routeAddDefault(
    name: name,
    route: .init(ipv4Gateway: ipv4Gateway, ipv6Gateway: ipv6Gateway)
)
```

`LinuxPod.create()` 内でこの `setupInterface` が呼ばれる際、
`setDefaultRoute: true`(最初のインタフェース)のとき `ipv4Gateway` の値が
vminitd 経由でゲスト Linux の default route(via)に直接設定される。

**`NATNetworkInterface.ipv4Gateway` = ゲスト VM の default route の向き先。これは証明された事実。**

### 1.2 pod VM の default route は現状 `.1`(vmnet host bridge)

`PodShimService.bootVM` (PodHost/PodShimService.swift:669):

```swift
let gatewayIP = "\(subnetBase).1"   // 常に host bridge .1

let iface = NATNetworkInterface(
    ipv4Address: try CIDRv4("\(ipStr)/24"),
    ipv4Gateway: try IPv4Address(gatewayIP),   // ← .1 がゲスト default route になる
    reference: refBox.ref
)
```

**pod VM の現状 default route = `.1`(vmnet host bridge)。**

### 1.3 nft prerouting が効くのはどこか

ProxyReconciler が生成する nft ルールセット (`ProxyReconciler.swift:22-31`):

```
chain prerouting {
    type nat hook prerouting priority -100; policy accept;
    ...DNAT rules...
}
```

Linux の `type nat hook prerouting` は **自機を通過(forward)するパケット**に作用する。
具体的には gateway VM のルート netns に届いたパケット、かつ `ip_forward=1` で forwarding が有効なとき。

pod が ClusterIP(`10.96.x.x`)に向けてパケットを送るとき:
- default route が `.1`(host bridge)→ パケットは vmnet が macOS 側に吸収 → gateway VM を通らない → **nft DNAT が当たらない**
- default route が `.5`(gateway VM)→ パケットは L2 で `.5` に届く → gateway VM の prerouting chain で DNAT 適用 → **正しく動く**

### 1.4 ADR-0005 の必須設計条件を現状実装が満たしていない

ADR-0005 §必須設計条件:

> **Pod VM のデフォルトルートを gateway に向けること。**
> reply が届かないのは client に ClusterIP へのルートがなく ARP が発生するため。
> デフォルトルートが gateway を向いていれば ARP なしで L2 直送できる。

**現状の `PodShimService.bootVM` は `.1` を使っており、この条件を満たしていない。**

なぜ現状の e2e が通っているかは不明。N-10 実装時に実機で before/after を確認することを推奨。

### 1.5 gateway VM 自体の default route

ADR-0011 G8 節:

> ゲートウェイ VM は `NATNetworkInterface` が default route を `.1`(自分自身)に設定する。

`GatewayVM.ensureRunning` は `startPod(pod:)` を呼ぶ。
`startPod` → `bootInProcess` → `bootVM` の中で `gatewayIP = "\(subnetBase).1"` が使われるため、
gateway VM も `.1`(vmnet host bridge)を経由する。
これは gateway VM が自身で NAT をするためにループしない。インターネット egress は `.1` → macOS NAT で担保。

---

## 2. 正しい設計: 「pod の default route を自ノード gateway VM IP に」

### 2.1 基本方針

- **pod VM の default route(`NATNetworkInterface.ipv4Gateway`)を自ノードの gateway VM IP に変更する**
  - シングルノード: `.5`
  - worker1: `.6`
  - worker2: `.7`
- **gateway VM の default route は `.1` のまま変えない**(gateway VM が自分を向いてループしないよう)
- **resolv.conf は変えない**(`10.96.0.10`=kube-dns ClusterIP のまま。ClusterIP の DNAT は gateway VM の nft が処理する)

### 2.2 パケット経路(修正後)

```
pod VM (IP=.8〜.254, default route=自ノード gateway IP e.g. .6)
  └─ ClusterIP(10.96.x.x)宛 → default route via .6 → L2 で .6(worker1 gateway VM)に届く
       └─ gateway VM の nft prerouting DNAT: ClusterIP → Pod IP
       └─ gateway VM の nft postrouting masquerade
       └─ reply: Pod → vmnet L2 → gateway VM → masquerade un-map → pod へ
  └─ DNS(10.96.0.10)宛 → default route via .6(gateway VM)
       └─ nft DNAT: 10.96.0.10:53 → coreDNSIP(.4):53
  └─ インターネット宛 → default route via .6(gateway VM)
       → gateway VM の default route(.1) → macOS vmnet NAT → 外

gateway VM (IP=.5/.6/.7, default route=.1=macOS)
  └─ ip_forward=1、masquerade でルータとして機能
```

### 2.3 vmnet L2 の到達性

全 VM(pod VM・gateway VM)は同一 vmnet L2 セグメントにいる(ADR-0022)。
pod VM の default route を自ノード gateway VM IP(`.5`/`.6`/`.7`)に変えても、
同一 /24 内なので L2 直接到達できる。gateway VM が IP プールから除外されている
(`reserveGatewayIP`)ため ARP 応答は gateway VM が行う。

---

## 3. 変更が必要な箇所

| 箇所 | 変更内容 | タスク |
|---|---|---|
| `PodShimService.bootVM` (PodHost/PodShimService.swift:669) | `gatewayIP` を `.1` 固定から `VmnetSource.injected.gateway` 注入値に変更 | N-10 |
| `PodRuntimeImpl.bootInProcess` | `VmnetSource.injected` の `gateway:` を `nodeContext.gatewayIP` に変更(pod 用)。gateway VM 起動は `owner.actualGateway`(.1)のまま | N-4 |
| `PodRuntimeImpl.startPod` | `NodeNetworkContext`(自ノードの gateway IP/UID)を受け取り `bootInProcess` に渡す | N-4 |
| `PodRuntimeImpl.allocateIP` | `.5`〜`.4+nodeCount` をノード数ぶん gateway 用に予約 | N-4 |
| `GatewayVM.init` | `gatewayIP` と `gatewayUID` を引数化(`.5` 固定撤廃) | N-5 |
| `PodRuntimeImpl.gatewaySocketPath()` | 固定 UID 撤廃 → `gatewaySocketPath(uid:)` に変更 | N-4 |
| `ServiceProxyController` | N 個の `GatewayControl` への fan-out | N-6 |
| `PodController-i` | `NodeNetworkContext` を自ノード NodeDescriptor から生成して `startPod` に渡す | N-7 |

### 重要: gateway VM 自体の起動時は `.1` を維持する

`PodRuntimeImpl.bootInProcess` を変更するとき、
gateway VM の `VmnetSource.injected.gateway:` は `owner.actualGateway`(= `.1`)のままにする。
`nodeContext.gatewayIP` を gateway VM 起動にも渡すと自分を向いてループする。

判別方法: `pod.uid == PodRuntimeImpl.gatewayUID` のとき `.1` を使う、
または専用の `bootGatewayInProcess` パスを維持する。

---

## 4. リスク

### 4.1 現状 e2e が通っている理由の不明さ

現状 `bootVM` が `.1` を gateway として渡していながら e2e が通っている理由が不明。
N-10 実装時に実機で before/after を確認することを推奨する。

### 4.2 nft fan-out の一貫性

`ServiceProxyController` が N 個の gateway に fan-out する際、途中で一部が失敗すると
ノード間で nft ルールが不一致になる。v1 は partial failure を WARNING ログで無視する方針で許容。

### 4.3 multi-node 時の VmnetSource.injected の `gateway:` フィールドの意味変更

現状 `VmnetSource.injected` の `gateway:` は `owner.actualGateway`(vmnet host bridge `.1`)を渡している。
N-4/N-10 の変更後は pod 用は `nodeContext.gatewayIP`(`.5`/`.6`/`.7`)になる。
この「フィールドの意味」が変わることを `VmnetSource` の型 doc コメントに明記する必要がある。

---

## 5. Swift 型シグネチャ提案

### 5.1 NodeNetworkContext — ノード文脈を運ぶ値型

```swift
/// startPod に渡すノードネットワーク文脈。
/// PodController-i が自ノードの NodeDescriptor から生成して渡す。
public struct NodeNetworkContext: Sendable {
    /// このノードの gateway VM の IP (例: "192.168.200.5", "192.168.200.6", ...)。
    /// pod VM の NATNetworkInterface.ipv4Gateway に設定される(ゲスト default route になる)。
    public let gatewayIP: String

    /// gateway VM の shim socket に使われる UID (例: "kanata-gateway-host", "kanata-gateway-worker1")。
    /// gatewaySocketPath(uid:) の引数として使う。
    public let gatewayUID: String

    public init(gatewayIP: String, gatewayUID: String) {
        self.gatewayIP = gatewayIP
        self.gatewayUID = gatewayUID
    }
}
```

### 5.2 PodRuntime.startPod シグネチャ変更

```swift
// 変更前
public func startPod(pod: PodSpec) async throws -> PodRuntimeStatus

// 変更後 (N-4)
public func startPod(pod: PodSpec, nodeContext: NodeNetworkContext) async throws -> PodRuntimeStatus
```

`PodSpec` 自体には `nodeContext` を埋め込まない。K8s オブジェクトに対応する純粋なデータ型にインフラ文脈を混入させない。

### 5.3 PodRuntimeImpl.bootInProcess への伝達

```swift
// N-4: bootInProcess のシグネチャ変更
@available(macOS 26.0, *)
private func bootInProcess(
    uid: String, pod: PodSpec, assignedIP: String, socketPath: String,
    nodeGatewayIP: String   // ← 追加。pod 用: nodeContext.gatewayIP。gateway VM 用: owner.actualGateway(.1)
) async throws -> (PodHost.PodShimService, Task<Void, Never>, Date)

// VmnetSource.injected の gateway: を nodeGatewayIP に変更
service = PodHost.PodShimService(
    ...
    injectedVmnetSource: .injected(
        ref: refBox,
        subnet: owner.actualSubnet,
        gateway: nodeGatewayIP   // ← pod 用は自ノード gateway IP、gateway VM 用は .1
    ),
    ...
)
```

### 5.4 PodShimService.bootVM での gateway 値の使い方(N-10)

```swift
// 変更後 (PodShimService.swift:669 付近)
// 注入された gateway をそのまま使う(.1 固定を撤廃)
switch source {
case .injected(let injectedRef, let subnet, let gateway):
    refBox = injectedRef
    resolvedSubnet = subnet.isEmpty ? nil : subnet
    resolvedGateway = gateway   // ← フィールド追加
}

// 従来の gatewayIP 計算を変更:
// 変更前: let gatewayIP = "\(subnetBase).1"
// 変更後:
let gatewayIP: String
if !resolvedGateway.isEmpty {
    gatewayIP = resolvedGateway   // 注入値を使う
} else {
    gatewayIP = "\(subnetBase).1"  // フォールバック(後方互換)
}
```

### 5.5 PodRuntimeImpl.gatewaySocketPath の変更

```swift
// 変更前
public func gatewaySocketPath() -> String?    // 固定 gatewayUID を内部で使う

// 変更後 (N-4)
public func gatewaySocketPath(uid: String) -> String?   // uid を外から渡す
```

GatewayVM が `execInGW` を呼ぶ際は `nodeContext.gatewayUID` を渡す。

### 5.6 GatewayVM.init シグネチャ変更

```swift
// 変更前
public init(
    natKernelPath: String,
    podSubnet: String,          // .5 を内部で計算
    podRuntime: PodRuntimeImpl,
    ...
)

// 変更後 (N-5)
public init(
    natKernelPath: String,
    podSubnet: String,
    gatewayIP: String,          // 外から注入(".5", ".6", ... の計算は KanataCommand が行う)
    gatewayUID: String,         // "kanata-gateway-host", "kanata-gateway-worker1", ...
    podRuntime: PodRuntimeImpl,
    ...
)
```

### 5.7 ShimEntry への追加

```swift
struct ShimEntry: Sendable {
    // ...既存フィールド...

    /// このエントリが属するノードの gateway 文脈。
    /// nil = ホストノード単体 or 旧バージョン互換エントリ(後方互換)。
    var nodeContext: NodeNetworkContext?
}
```

---

## 6. N-4 / N-7 / N-10 への実装契約まとめ

| タスク | 契約 |
|---|---|
| N-4 | `startPod(pod:nodeContext:)` を追加。`bootInProcess` に `nodeGatewayIP` を渡す。gateway VM 自身の起動は `owner.actualGateway`(.1)を維持。`gatewaySocketPath(uid:)` を公開。IP プール予約をノード数ぶん(`.5`〜`.4+nodeCount`)に変更 |
| N-5 | `GatewayVM.init(gatewayIP:gatewayUID:)` を引数化。uid=`kanata-gateway-<nodeName>` で起動。`gatewaySocketPath(uid: gatewayUID)` を使う |
| N-6 | `ServiceProxyController` が `[GatewayControl]` を受け取り fan-out |
| N-7 | `PodController-i` が `NodeNetworkContext` を持ち、`startPod(pod:nodeContext:)` に渡す |
| N-10 | `PodShimService.bootVM` の `gatewayIP` を注入された `VmnetSource.injected.gateway` から取るよう変更(`.1` ハードコードを撤廃)。これにより pod の default route が自ノード gateway VM IP になる。`VmnetSource` の型 doc を更新して `gateway:` の意味変更を明記する |
