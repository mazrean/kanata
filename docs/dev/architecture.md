# アーキテクチャ概観

kanata は macOS (Apple Silicon) ホストを Kubernetes ワーカーノードとして参加させる Swift 製エージェント。
1 Kubernetes Pod = 1 軽量 Linux VM (Apple Containerization フレームワーク) という対応関係が最大の特徴。

---

## コンポーネント全体図

```
  ┌──────────────────────────────────────────────────────────────────┐
  │  macOS ホスト                                                     │
  │                                                                  │
  │  ┌─────────────────────────────────────────────────────────┐     │
  │  │  kanata (メインデーモン)                                  │     │
  │  │                                                         │     │
  │  │  KubeletServer ──── 10250/HTTPS ◄── apiserver           │     │
  │  │  NodeController ──────────────────► apiserver           │     │
  │  │  PodController  ──────────────────► apiserver           │     │
  │  │  GatewayVM      ────────────────── GatewayVM shim       │     │
  │  │  ControlPlane   ── manifest materialize                 │     │
  │  │  StaticPodSource── fs watch                             │     │
  │  └───────────────────────┬─────────────────────────────────┘     │
  │                          │ UDS gRPC (PodShim service)            │
  │        ┌─────────────────┼─────────────────────────┐            │
  │        │                 │                         │            │
  │  ┌─────▼────┐   ┌────────▼────┐         ┌──────────▼────────┐   │
  │  │ pod-shim │   │  pod-shim   │   ...   │ gateway-vm shim   │   │
  │  │ (Pod A)  │   │  (Pod B)    │         │ (kanata-gateway)  │   │
  │  └─────┬────┘   └────────┬────┘         └──────────┬────────┘   │
  │        │                 │                         │            │
  │  ┌─────▼────┐   ┌────────▼────┐         ┌──────────▼────────┐   │
  │  │ Linux VM │   │  Linux VM   │         │  GatewayVM        │   │
  │  │ (Pod A)  │   │  (Pod B)    │         │  (NAT カーネル)   │   │
  │  └──────────┘   └─────────────┘         └───────────────────┘   │
  │                                                                  │
  │  kanata-netd (launchd デーモン)                                   │
  │    vmnet VmnetNetwork 所有 / XPC Mach service (io.kanata.netd)    │
  │                                                                  │
  └──────────────────────────────────────────────────────────────────┘

  ┌───────────────────────────┐
  │  CP static pods (VM 群)   │
  │  kube-apiserver  (.2)     │  ◄── kanata NodeController / PodController
  │  etcd            (.3)     │
  │  CoreDNS         (.4)     │
  │  kube-controller-manager  │
  │  kube-scheduler           │
  └───────────────────────────┘
```

- vmnet サブネット(デフォルト `192.168.200.0/24`)上で GatewayVM・CP・通常 Pod が通信する。
- ゲートウェイ VM は `.1`、kube-apiserver は `.2`、etcd は `.3`、CoreDNS は `.4` に固定。
- 通常 Pod は `.5`〜`.254`(`.1` ゲートウェイ・`.2`/`.3`/`.4` CP 予約を除く先頭空き)から動的に IP を受け取る。

---

## シムプロセス方式 (ADR-0004)

kanata 本体がクラッシュ・再起動しても Pod VM を生かし続けるため、Pod 1 つにつき 1 つの
`kanata-pod-shim` プロセスを spawn する。VM のライフサイクル(VZVirtualMachine・VmnetNetwork)
はすべて shim が所有する。

```
kanata ──spawn──► kanata-pod-shim
                      │ 所有
                      ├── VZVirtualMachine (Linux VM)
                      ├── VmnetNetwork     (vmnet)
                      └── Linux containers (LinuxPod)

kanata crash → shim は孤立プロセスとして生存
kanata restart → 同一 UDS に再接続して Status RPC で引き継ぎ
```

kanata と shim の IPC は Unix Domain Socket 上の gRPC (`PodShim` サービス: `shim.proto`)。
ソケットパスは `/tmp/kanata-shim-<pod-uid>.sock`、PID ファイルは `/tmp/kanata-shim-<pod-uid>.pid`。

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

```
GatewayVM (kanata 内 actor)
  │
  ├─ ServiceInformer / EndpointSliceInformer → apiserver watch
  │
  ├─ ProxyReconciler
  │     nft ルールセット生成 → applyNftRuleset()
  │     → shim Exec RPC → gw コンテナ → nft -f - → VM ルート netns
  │
  └─ DnsZoneReconciler
        hosts ファイル生成 → applyDNSZone()
        → <runDir>/coredns/cluster.hosts をアトミック書き込み
        → virtiofs で CoreDNS static pod VM に同期 → hosts プラグイン自動 reload
```

ゲートウェイ VM のコンテナ (`gw`) は `LinuxContainer` が network namespace を独立させないため
VM ルート netns を共有する。`execInContainer` で nft を直接 VM ルート netns に適用できる。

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
| GatewayVM | `podSubnet.1` |
| kube-apiserver | `podSubnet.2` |
| etcd | `podSubnet.3` |
| CoreDNS | `podSubnet.4` |
| controller-manager / scheduler | 動的 (`.5`〜`.254`) |

PKI/kubeconfig 生成は `e2e/cp-bootstrap.sh` (openssl 依存)。manifest 生成はバイナリ内蔵。

---

## Pod 基盤: LinuxPod (ADR-0006)

各 Pod は Apple Containerization の `LinuxPod` の上で動作する。
`LinuxPod` はコンテナ単位の再起動 API を持たないため、コンテナ死亡時は VM ごと再起動する
(代替 A)。これは K8s の「再起動で rootfs リセット」セマンティクスに合致する。

詳細: [../adr/0006-linuxpod-as-pod-substrate.md](../adr/0006-linuxpod-as-pod-substrate.md)

---

## vmnet とネットワーク所有権 (ADR-0008)

vmnet の `VmnetNetwork` はプロセスをまたいで共有できないため、`kanata-netd` が所有する。
各 `kanata-pod-shim` は `kanata-netd` に XPC Mach service 経由でネットワーク blob
(`vmnet_network_copy_serialization` の生 `xpc_object_t`)を問い合わせて再構築する。

```
kanata-netd
  VmnetNetwork 所有 (vmnet framework リンク必須)
  XPC Mach service: io.kanata.netd
    getNetworkBlob → raw xpc_object_t (networkBlob) + subnet + mask を返す

kanata-pod-shim
  XPC client → kanata-netd → blob 取得 → VM の vmnet 再構築
```
