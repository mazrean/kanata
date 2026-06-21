# アーキテクチャ概観

kanata は macOS (Apple Silicon) ホストを Kubernetes ワーカーノードとして参加させる Swift 製エージェント。
1 Kubernetes Pod = 1 軽量 Linux VM (Apple Containerization フレームワーク) という対応関係が最大の特徴。

---

## コンポーネント全体図

### 単ノード構成（`--config` 省略時、後方互換）

```
  ┌─────────────────────────────────────────────────────────────────────┐
  │  macOS ホスト                                                        │
  │                                                                     │
  │  ┌──────────────────────────────────────────────────────────────┐   │
  │  │  kanata (唯一の出荷バイナリ)                                   │   │
  │  │                                                              │   │
  │  │  KubeletServer  ──── 10250/HTTPS ◄── apiserver              │   │
  │  │  NodeController ───────────────────► apiserver              │   │
  │  │  PodController  ───────────────────► apiserver              │   │
  │  │  GatewayVM      ─────────────────── GatewayVM PodShim       │   │
  │  │  ControlPlane   ── manifest materialize                     │   │
  │  │  StaticPodSource── fs watch                                 │   │
  │  │  VmnetSupport   ── VmnetNetwork 所有 (in-process)           │   │
  │  │                                                              │   │
  │  │  ┌──────────────────────────────────────────────────────┐   │   │
  │  │  │  PodHost (in-process)                                │   │   │
  │  │  │  ┌─────────────────┐  ┌─────────────────┐           │   │   │
  │  │  │  │  PodShimService │  │  PodShimService │  ...      │   │   │
  │  │  │  │  (Pod A)        │  │  (Pod B)        │           │   │   │
  │  │  │  └────────┬────────┘  └────────┬────────┘           │   │   │
  │  │  │           │ ループバック UDS gRPC (KanataShimAPI)    │   │   │
  │  │  │  ┌────────▼────────┐  ┌────────▼────────┐           │   │   │
  │  │  │  │  Linux VM       │  │  Linux VM       │           │   │   │
  │  │  │  │  (Pod A)        │  │  (Pod B)        │           │   │   │
  │  │  │  └─────────────────┘  └─────────────────┘           │   │   │
  │  │  └──────────────────────────────────────────────────────┘   │   │
  │  └──────────────────────────────────────────────────────────────┘   │
  │                                                                     │
  └─────────────────────────────────────────────────────────────────────┘

  ┌───────────────────────────┐
  │  CP static pods (VM 群)   │
  │  kube-apiserver  (.2)     │  ◄── kanata NodeController / PodController
  │  etcd            (.3)     │
  │  CoreDNS         (.4)     │
  │  kube-controller-manager  │
  │  kube-scheduler           │
  └───────────────────────────┘
```

### マルチノード構成（ADR-0023 / `kanata create cluster <name> --config cluster.yaml`）

1プロセス・1 vmnet network のまま、複数の論理ノードを同一クラスタに収容する。

```
  run-node プロセス (1 クラスタ)
  │
  ├─ 【共有】VmnetNetworkOwner ─── vmnet network 1つ (予約 1)
  ├─ 【共有】PodRuntimeImpl ────── 全ノードの pod/gateway VM を共有 IP プールで抱える
  ├─ 【共有】APIServerProxy ─────── 127.0.0.1:6443 → apiserver
  ├─ 【共有】ControlPlaneStaticPods + StaticPodSource ── CP manifest (ホストノードのみ)
  ├─ 【共有】PKI / CSR / kubeconfig
  │
  ├─ 【node: <host> (control-plane)】
  │     NodeController + PodController + KubeletServer(:base) + GatewayVM(.5)
  ├─ 【node: <cluster>-worker (worker)】
  │     NodeController + PodController + KubeletServer(:base+1) + GatewayVM(.6)
  └─ 【node: <cluster>-worker2 (worker)】
        NodeController + PodController + KubeletServer(:base+2) + GatewayVM(.7)
```

- **1プロセス・1 vmnet 予約**のまま `kubectl get nodes` に複数ノードが表示される。
- ノードは `daemonEndpoints.kubeletEndpoint.Port`(ノード別ポート・同一ホスト IP)で区別される。
- 各ノードが独立した `GatewayVM`(UID=`kanata-gateway-<node>`)を持つ。
- `ServiceProxyController` は単一 informer で Service/EndpointSlice を watch し、N 個の GatewayVM に fan-out して nft ルールセットを適用する。
- `--config` 省略時は単ノード構成(後方互換)。

詳細: [../adr/0023-virtual-multi-node.md](../adr/0023-virtual-multi-node.md)

---

### IP プラン (vmnet サブネット内)

単ノード・マルチノード共通の割当規則:

| アドレス | 用途 |
|---|---|
| `podSubnet.1` | vmnet host bridge |
| `podSubnet.2` | kube-apiserver (static pod 固定 IP) |
| `podSubnet.3` | etcd (static pod 固定 IP) |
| `podSubnet.4` | CoreDNS (static pod 固定 IP) |
| `podSubnet.5` | ホストノード GatewayVM |
| `podSubnet.6` | worker1 GatewayVM (マルチノード時) |
| `podSubnet.7` | worker2 GatewayVM (マルチノード時) |
| `podSubnet.(5+N)〜.254` | 通常 pod の動的 IP プール |

各 pod の default route は自ノードの GatewayVM IP を向く。GatewayVM が ip_forward + masquerade で `podSubnet.1`(vmnet host bridge)→ macOS vmnet NAT → internet へ転送する。

---

## Pod ホスティング: in-process PodHost

Pod の VM ライフサイクル管理は `PodHost` モジュールの `PodShimService` が in-process で担う。
別プロセスの spawn は行わない。`VZVirtualMachine`・`VmnetNetwork`・`LinuxPod` はすべて
`kanata` プロセス内に所有される。

```
kanata プロセス
  │
  └── PodHost (in-process)
        │ PodShimService (Pod A) ─── VZVirtualMachine / VmnetNetwork / LinuxPod
        │ PodShimService (Pod B) ─── VZVirtualMachine / VmnetNetwork / LinuxPod
        └── ...

PodRuntime ◄──ループバック UDS gRPC (KanataShimAPI / shim.proto)──► PodShimService
```

IPC は Unix Domain Socket 上の gRPC (`PodShim` サービス: `shim.proto`)。ループバックのみ。
ソケットパスは `/tmp/kanata-shim-<pod-uid>.sock`。

vmnet ネットワーク所有権は `VmnetSupport` モジュールが `kanata` プロセス内で直接保持する。
外部デーモン・XPC は使用しない (M23 Stage A)。

詳細: [../adr/0004-shim-process-per-pod.md](../adr/0004-shim-process-per-pod.md)

---

## kubelet API データフロー

### Node 登録 / Lease

```
kanata 起動
  │
  ├─ bootstrap mode on → ClientCSRBootstrapper
  │     bootstrap token で apiserver 接続
  │     → client CSR 提出 (CN=system:node:<name>, O=system:nodes)
  │     → node client cert 取得
  │     → 以降の全 API 呼び出しを node identity で行う
  │
  ├─ NodeController.registerNode()
  │     POST /api/v1/nodes  (virtual-kubelet taint 付き)
  │
  └─ NodeController (Lease ループ)
        PUT /apis/coordination.k8s.io/v1/namespaces/kube-node-lease/leases/<node>
        (デフォルト 10s 間隔)
```

Node Status の更新(CPU / メモリ allocatable・Ready 条件)は SwiftkubeModel に
`declaredFeatures` フィールドがないため `RawRestClient` 経由の raw JSON PUT で行う。

詳細: [../adr/0013-node-identity-kubelet-bootstrap.md](../adr/0013-node-identity-kubelet-bootstrap.md)

---

### Pod reconcile

```
apiserver
  │ watch /api/v1/pods?fieldSelector=spec.nodeName=<node>
  ▼
PodInformer (PodController)
  │ ADDED / MODIFIED / DELETED イベント
  ▼
PodController.workQueue
  │
  ├─ validatePodSpec → 非対応フィールド検出 → Pod Failed + Event
  │
  └─ 対応 Pod → PodRuntime
        │
        ├─ ADDED: startPod()
        │     IP 割当 → shim spawn → CreatePod RPC → VM ブート
        │     → Pod status: Running
        │
        └─ DELETED: stopPod()
              StopPod RPC → shim が VM を停止
```

StaticPodSource(静的 Pod)からのイベントも同じ `PodController` のワークキューに流れる。
静的 Pod は `kanata.io/static-pod: "true"` アノテーションで識別され、
`kanata.io/static-pod-ip` アノテーションで固定 IP を受け取る。

詳細: [../adr/0014-static-pods-and-self-hosted-control-plane.md](../adr/0014-static-pods-and-self-hosted-control-plane.md)

---

### logs

```
kubectl logs <pod>
  │ GET /containerLogs/{ns}/{pod}/{container}
  ▼
KubeletServer (Hummingbird HTTPS)
  │
  └─ LogReader
        shim socket → Statistics / PodRuntime からのログ取得
        (CRI ログ形式: <run-dir>/pods/<uid>/logs/<container>.log)
```

---

### exec / attach

```
kubectl exec -it <pod> -- <cmd>
  │ GET /exec/{ns}/{pod}/{container} (WebSocket v5.channel.k8s.io)
  ▼
KubeletServer
  │ WebSocket upgrade (HummingbirdWebSocket)
  │
  ├─ SubjectAccessReviewer → nodes/proxy 認可確認
  ├─ PeerCertCaptureTLSChannel / PeerCertCaptureHandler → mTLS peer cert 取得
  │
  └─ ExecRunner
        kanata → PodRuntime → shim の Exec RPC (streaming bidi gRPC)
        → VM 内 vminitd CreateProcess → pty / pipes
```

kanata は WebSocket `v5.channel.k8s.io` のみを実装し、SPDY を実装しない。
K8s 1.36+ (KEP-4006 Phase 2) が前提。詳細: [../adr/0003-k8s-1.36-websocket-exec-only.md](../adr/0003-k8s-1.36-websocket-exec-only.md)

---

## ゲートウェイ VM と Service / DNS

ClusterIP Service の DNAT と Pod 向けクラスタ DNS は GatewayVM が担う。
マルチノード構成ではノードごとに 1 つの GatewayVM インスタンスが存在し、
`ServiceProxyController` が単一の informer から N 個の GatewayVM へ nft ルールセットを fan-out する。

```
ServiceProxyController (共有 informer)
  │
  ├─ ServiceInformer / EndpointSliceInformer → apiserver watch (クラスタ単位で 1 セット)
  │
  └─ N 個の GatewayVM へ fan-out
        ├─ GatewayVM[host]    (UID=kanata-gateway-<host>,    IP=podSubnet.5)
        ├─ GatewayVM[worker]  (UID=kanata-gateway-<worker>,  IP=podSubnet.6)  ← マルチノード時
        └─ GatewayVM[worker2] (UID=kanata-gateway-<worker2>, IP=podSubnet.7)  ← マルチノード時

各 GatewayVM:
  ├─ ProxyReconciler
  │     nft ルールセット生成 → applyNftRuleset()
  │     → shim Exec RPC → gw コンテナ → nft -f - → VM ルート netns
  │
  └─ DnsZoneReconciler  (ホストノードの GatewayVM のみ担当)
        hosts ファイル生成 → applyDNSZone()
        → <runDir>/coredns/cluster.hosts をアトミック書き込み
        → virtiofs で CoreDNS static pod VM に同期 → hosts プラグイン自動 reload
```

ゲートウェイ VM のコンテナ (`gw`) は `LinuxContainer` が network namespace を独立させないため
VM ルート netns を共有する。`execInContainer` で nft を直接 VM ルート netns に適用できる。

GatewayVM の UID は単ノード時 `"kanata-gateway"`、マルチノード時 `"kanata-gateway-<nodeName>"` となる。
gateway VM 自身の default route は `podSubnet.1`(vmnet host bridge)を向く。
通常 pod の default route は自ノードの GatewayVM IP を向き、GatewayVM が internet への masquerade を担う。
GatewayVM が停止すると当該ノードの pod ネットワークは機能しなくなる(開発用途の割り切り)。

CoreDNS は M18 以降 GatewayVM 内から CP static pod (`podSubnet.4`) に移設済み。
詳細: [../adr/0011-gateway-vm-netns-and-control-protocol.md](../adr/0011-gateway-vm-netns-and-control-protocol.md)

---

## static pod と自前コントロールプレーン (ADR-0014)

kanata はデフォルトで CP static pod manifest を Resource Bundle から起動する。

```
kanata 起動
  │
  ├─ ControlPlaneStaticPods.materialize()
  │     Bundle.module の control-plane/*.yaml を読み込み
  │     {{CP_APISERVER_IP}} 等のトークンを置換
  │     → --cp-manifest-dir (デフォルト ~/.kanata/static-pods) に書き出し
  │
  └─ StaticPodSource
        manifest ディレクトリを監視 → PodController に Pod イベントを供給
        → etcd / kube-apiserver / kube-controller-manager / kube-scheduler が VM として起動
```

CP コンポーネントの IP 配置:

| コンポーネント | 固定 IP |
|---|---|
| vmnet host bridge | `podSubnet.1` |
| kube-apiserver | `podSubnet.2` |
| etcd | `podSubnet.3` |
| CoreDNS | `podSubnet.4` |
| ホストノード GatewayVM | `podSubnet.5` |
| controller-manager / scheduler | 動的 (`.8`〜`.254`、マルチノード時は worker GatewayVM の数だけ後ろにずれる) |

PKI/kubeconfig 生成は `e2e/cp-bootstrap.sh` (openssl 依存)。manifest 生成はバイナリ内蔵。

---

## Pod 基盤: LinuxPod (ADR-0006)

各 Pod は Apple Containerization の `LinuxPod` の上で動作する。
`LinuxPod` はコンテナ単位の再起動 API を持たないため、コンテナ死亡時は VM ごと再起動する
(代替 A)。これは K8s の「再起動で rootfs リセット」セマンティクスに合致する。

詳細: [../adr/0006-linuxpod-as-pod-substrate.md](../adr/0006-linuxpod-as-pod-substrate.md)

---

## vmnet とネットワーク所有権 (ADR-0008 / M23)

vmnet の `VmnetNetwork` はプロセスをまたいで共有できない。
M23 Stage A 以降、`VmnetSupport` モジュールが `kanata` プロセス内で直接所有する。
外部デーモン・XPC は不要。

```
kanata プロセス
  VmnetSupport (VmnetNetworkOwner)
    VmnetNetwork 所有 (vmnet framework in-process リンク)
      │
      └─ PodHost の各 PodShimService が VmnetNetwork を参照して VM に渡す
```

1 クラスタあたりの vmnet 予約は kanata プロセス 1 つ分(= 1 予約)で済む。
詳細: [../adr/0022-vmnet-ownership-in-process.md](../adr/0022-vmnet-ownership-in-process.md) (ADR-0022)
