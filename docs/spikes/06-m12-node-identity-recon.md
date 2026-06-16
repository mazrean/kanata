# Spike 06: M12 node identity 化 — recon(壁の先行剥がし)

## 目的

auth-core(task #2)が本実装を始める前に、壁を先行発見して最短経路を確定する。
実機クラスタ(kind-kanata-m10)が Docker daemon 停止で利用不可だったため、
コード読解 + Kubernetes 仕様知識で可能な範囲を確定し、
実機確認が必要な項目を明示する。

---

## 1. 承認経路の結論

### client CSR(signerName=kubernetes.io/kube-apiserver-client-kubelet)の自動承認

**結論: bootstrap token 経由(経路 A)を採用する。**

| 経路 | requestor | 承認方法 | 判定 |
|------|-----------|----------|------|
| A: bootstrap token | system:bootstrappers グループ | kube-controller-manager csrapprover が自動承認 | ✅ 採用 |
| B: admin kubeconfig | kubernetes-admin | 自動承認されない(手動/csrapprover 非対象) | ❌ |

#### 根拠

- kube-controller-manager の csrapprover は
  `signerName=kubernetes.io/kube-apiserver-client-kubelet` かつ
  requestor が `system:bootstrappers` グループに属する CSR を **自動承認** する。
  (k8s 公式仕様、kind はデフォルトで csrapprover を有効化)
- kind cluster-m10.yaml に `--controllers` の追加/除外設定はなく、デフォルト(csrapprover 有効)のまま。
- bootstrap token は `kubeadm token create --ttl=0` で発行できる。
  kube-system に `type=bootstrap.kubernetes.io/token` の Secret が作られる。
  groups には `system:bootstrappers:kubeadm:default-node-token` が自動付与される。

#### e2e での bootstrap token フロー

```
1. kubeadm token create --ttl=0 --context kind-kanata-m10
   → <id>.<secret> 形式のトークン文字列を取得

2. kanata 起動時に --bootstrap-token=<token> を渡す
   (または環境変数/ファイル経由)

3. kanata が KubernetesRawRestClient を:
   authentication=.bearer(token: "<id>.<secret>") + kubeClient.config の masterURL/trustRoots
   で生成し、client CSR を POST /apis/certificates.k8s.io/v1/certificatesigningrequests

4. csrapprover が自動承認 → certificate が付与される

5. PEM を NIOSSLCertificate/NIOSSLPrivateKey にパース → x509 authentication の新 RawRestClient を生成
```

#### 実機確認が必要な項目(team-lead 向け)

- [ ] `kubectl --context kind-kanata-m10 get clusterroles | grep bootstrapper`
  → `system:certificates.k8s.io:certificatesigningrequests:nodeclient` が存在するか
- [ ] `kubeadm token create --ttl=0 --context kind-kanata-m10` が通るか
  (kind の control-plane exec 内 or `kubectl create secret ...` 相当)
- [ ] client CSR を bootstrap token で submit → csrapprover が自動承認するか
  (curl か kubectl で直接実行)

---

## 2. RawRestClient 差し替え設計

### KubernetesClientConfig の構造(確認済み)

```swift
// Sources/KanataCore/RawRestClient.swift 経由
public struct KubernetesClientConfig: Sendable {
    public let masterURL: URL
    public let namespace: String
    public let authentication: KubernetesClientAuthentication  // ← ここだけ変える
    public let trustRoots: NIOSSLTrustRoots?
    public let insecureSkipTLSVerify: Bool
    public let timeout: HTTPClient.Configuration.Timeout
    public let redirectConfiguration: HTTPClient.Configuration.RedirectConfiguration
    public let proxyURL: URL?
    public let gzip: Bool

    public init(...) { ... }  // public init あり → authentication を変えた新インスタンス作成可能
}
```

### 差し替えパターン(Option A: bootstrap 完了後に再生成)

```swift
// main.swift での実装イメージ

// Step 1: bootstrap token 用の一時 rawRestClient を生成
let bootstrapToken = "<kubeadm token>" // CLI引数/環境変数から
let bootstrapConfig = KubernetesClientConfig(
    masterURL: kubeClient.config.masterURL,
    namespace: kubeClient.config.namespace,
    authentication: .bearer(token: bootstrapToken),
    trustRoots: kubeClient.config.trustRoots,
    insecureSkipTLSVerify: kubeClient.config.insecureSkipTLSVerify,
    timeout: kubeClient.config.timeout,
    redirectConfiguration: kubeClient.config.redirectConfiguration
)
let bootstrapRawClient = try KubernetesRawRestClient(config: bootstrapConfig, logger: logger)

// Step 2: client CSR を bootstrap token で submit → 自動承認待ち → PEM 取得
let (nodeCert, nodeKey) = try await clientCSRManager.bootstrap(
    rawRestClient: bootstrapRawClient
)
// bootstrapRawClient は不要になるので deinit で解放される(スコープから外れる)

// Step 3: x509 node client cert で新 rawRestClient を生成
let nodeConfig = KubernetesClientConfig(
    masterURL: kubeClient.config.masterURL,
    namespace: kubeClient.config.namespace,
    authentication: .x509(clientCertificate: nodeCert, clientKey: nodeKey),
    trustRoots: kubeClient.config.trustRoots,
    insecureSkipTLSVerify: kubeClient.config.insecureSkipTLSVerify,
    timeout: kubeClient.config.timeout,
    redirectConfiguration: kubeClient.config.redirectConfiguration
)
let rawRestClient = try KubernetesRawRestClient(config: nodeConfig, logger: logger)

// Step 4: 全コンポーネントを x509 rawRestClient で初期化して start()
let nodeController = NodeController(rawRestClient: rawRestClient, ...)
let podController = PodController(rawRestClient: rawRestClient, ...)
```

### macOS x509 の MTELG 制約(確認済み)

`KubernetesRawRestClient.init()` は常に `MultiThreadedEventLoopGroup(numberOfThreads: 1)` を生成する
(Sources/KanataCore/RawRestClient.swift:120-125)。
Network.framework が x509 の certificateChain で fatal になるため。
この実装は bootstrap token 用のインスタンスでも x509 用でも同様 → **変更不要**。

### 差し替え不要な理由

`Option A` では全コンポーネントを `start()` 呼び出し前に x509 rawRestClient で初期化するため:
- NodeController: `rawRestClient` は immutable private let → start() 前の初期化で完結
- PodController: `TokenManager` は `start()` 呼び出し後に Pod が来たとき生成される
  → bootstrap 完了後に start() を呼べば TokenManager も x509 client を使う
- CSRManager(serving): bootstrap token で初期化しても構わないが、
  serving CSR は node client cert の identity で出す必要がある
  → serving CSRManager も x509 rawRestClient で初期化する
- ServiceProxyController: main.swift の Task{} クロージャ内で `rawRestClient` をキャプチャ
  → bootstrap 完了後の x509 変数を参照するタイミングで生成される(問題なし)

**結論: 実行中の差し替えメソッドは不要。bootstrap 後に全コンポーネントを再 init するだけ。**

---

## 3. 注入先コンポーネントの棚卸し

| コンポーネント | rawRestClient の用途 | bootstrap後の扱い |
|---------------|---------------------|------------------|
| NodeController | Node create/status PUT, Lease CRUD | x509 client で init |
| PodController | Pod status PUT, Event POST | x509 client で init |
| TokenManager(PodController 内) | TokenRequest POST | PodController が x509 client を保持するため自動 |
| CSRManager(serving) | serving CSR submit/poll | x509 client で init(node identity で提出) |
| KubeTokenReviewer | TokenReview POST | x509 client で init |
| KubeSubjectAccessReviewer | SAR POST | x509 client で init |
| RawEndpointSliceClient → ServiceProxyController | EndpointSlice list/watch | Task クロージャ内で x509 変数キャプチャ → 自動 |

**CSRManager(client CSR 用)** は bootstrap 専用の一時オブジェクト。bootstrap 完了後は解放して良い。

---

## 4. CSR 順序設計(bootstrap() のシーケンス)

```
[起動時]
1. bootstrap token でアクセスできる一時 RawRestClient を生成

2. clientCSRBootstrap():
   a. openssl で client CSR(signerName=kubernetes.io/kube-apiserver-client-kubelet,
      CN=system:node:<node>, O=system:nodes)を生成
   b. POST /apis/certificates.k8s.io/v1/certificatesigningrequests
   c. csrapprover による自動承認を 60s ポーリング待ち
   d. certificate PEM を NIOSSLCertificate/NIOSSLPrivateKey にパース
   e. 失敗 → フェイルファースト(bootstrap token への暗黙フォールバック禁止)

3. x509 node client cert で RawRestClient 再生成

4. (csr-mode=on の場合) serving CSR bootstrap:
   CSRManager が x509 client(requestor=system:node:<node>)で serving CSR を POST
   → kubelet-csr-approver が requestor 検証して自動承認
   → 既存 bootstrap() がそのまま使える(CN/O は正しい)

5. 全コンポーネントを x509 rawRestClient で init → start()
```

### client CSR 生成の実装ポイント

CSRManager の `generateCSR()` は serving 用(signerName=kubelet-serving、SAN 付き)。
client CSR は:
- `signerName: kubernetes.io/kube-apiserver-client-kubelet`
- `usages: ["digital signature", "client auth"]`
- subject: `/CN=system:node:<nodeName>/O=system:nodes`
- SAN: **不要**(client cert に SAN は不要)

→ `CSRManager.buildCSRBody()` は static func なのでそのまま流用できる。
→ 新しく `clientCSRBootstrap()` を CSRManager に追加するか、専用の小さい関数を書く。

---

## 5. フェイルファースト設計

```swift
// bootstrap 失敗時は kanata 起動を fail させる(admin へのフォールバック禁止)
// M10 の CSR と同じ哲学

guard bootstrapMode != "off" else {
    // bootstrap-mode=off の場合は admin kubeconfig をそのまま使う(デフォルト・回帰防止)
    rawRestClient = try KubernetesRawRestClient(config: kubeClient.config, logger: logger)
    // ... 既存の初期化フロー
}

// bootstrap-mode=on
do {
    let (nodeCert, nodeKey) = try await clientCSRBootstrap(
        bootstrapToken: bootstrapToken,
        nodeName: nodeName,
        kubeConfig: kubeClient.config,
        logger: logger
    )
    rawRestClient = try KubernetesRawRestClient(
        config: kubeClient.config.replacing(authentication: .x509(clientCertificate: nodeCert, clientKey: nodeKey)),
        logger: logger
    )
} catch {
    logger.error("kanata: client CSR bootstrap failed — refusing to start with admin credentials",
                 metadata: ["error": .string("\(error)")])
    throw ExitCode(1)  // 偽 PASS 防止
}
```

**暗黙フォールバック禁止**: bootstrap 失敗時に admin kubeconfig を使い続けると
node identity の検証が通らない偽 PASS になる。M10 の CSR と同じ哲学。

---

## 6. 壁の一覧(実装前に確認が必要なもの)

| # | 壁 | 状態 | 対処 |
|---|-----|------|------|
| W1 | kind csrapprover が client CSR を自動承認するか | 要実機確認 | bootstrap token の system:bootstrappers グループ経由なら自動承認(仕様通り) |
| W2 | `kubeadm token create` が kind 内で使えるか | 要実機確認 | `kubectl exec kind-kanata-m10-control-plane -- kubeadm token create` か `kubectl create secret` で代替 |
| W3 | KubernetesClientConfig.replacing() は存在しない | コード確認済み | public init で全フィールド指定して新インスタンス生成が正しい方法 |
| W4 | bootstrap token の有効期限 | 設計課題 | e2e では `--ttl=0`(無期限)。本番は 24h TTL + TLS-bootstrapping credential rotation |
| W5 | client CSR の SAN なしで apiserver が reject しないか | 仕様上は問題なし | client cert に SAN は不要(apiserver は CN/O で認証) |
| W6 | node client cert 取得後の KubeletServer への配線変更なし確認 | コード確認済み | KubeletServer は rawRestClient を受け取らない(TokenReviewer/AccessReviewer 経由) |

---

## 7. auth-core 向け実装ステップ(具体的)

### Step A: CLI オプション追加(main.swift)

```swift
@Option(help: "Bootstrap mode: off (use admin kubeconfig) or on (client CSR bootstrap).")
var bootstrapMode: String = "off"

@Option(help: "Bootstrap token for client CSR (required when bootstrap-mode=on).")
var bootstrapToken: String = ""
```

### Step B: ClientCSRBootstrapper(新ファイル)

`Sources/KanataCore/ClientCSRBootstrapper.swift` を新規作成:

```swift
public func clientCSRBootstrap(
    bootstrapToken: String,
    nodeName: String,
    baseConfig: KubernetesClientConfig,
    approvalTimeoutSeconds: Int = 60,
    logger: Logger
) async throws -> (NIOSSLCertificate, NIOSSLPrivateKey)
```

実装:
1. bootstrap token 用の一時 `KubernetesRawRestClient` を生成
2. `generateClientCSR(nodeName:)` で openssl CSR 生成(SAN なし、client auth usage)
3. `CSRManager.buildCSRBody(signerName: "kubernetes.io/kube-apiserver-client-kubelet", usages: ["digital signature", "client auth"])` を流用
4. POST + pollForCertificate(60s タイムアウト)
5. PEM → NIOSSLCertificate/NIOSSLPrivateKey でリターン

### Step C: main.swift の bootstrap 分岐

```swift
// bootstrap-mode=on のとき
if bootstrapMode == "on" {
    guard !bootstrapToken.isEmpty else {
        logger.error("bootstrap-mode=on requires --bootstrap-token")
        throw ExitCode(1)
    }
    let (nodeCert, nodeKey) = try await clientCSRBootstrap(
        bootstrapToken: bootstrapToken, nodeName: nodeName,
        baseConfig: kubeClient.config, logger: logger
    )
    let nodeConfig = KubernetesClientConfig(
        masterURL: kubeClient.config.masterURL,
        namespace: kubeClient.config.namespace,
        authentication: .x509(clientCertificate: nodeCert, clientKey: nodeKey),
        trustRoots: kubeClient.config.trustRoots,
        insecureSkipTLSVerify: kubeClient.config.insecureSkipTLSVerify,
        timeout: kubeClient.config.timeout,
        redirectConfiguration: kubeClient.config.redirectConfiguration
    )
    rawRestClient = try KubernetesRawRestClient(config: nodeConfig, logger: logger)
} else {
    rawRestClient = try KubernetesRawRestClient(config: kubeClient.config, logger: logger)
}
// 以降の nodeController/podController は rawRestClient をそのまま受け取る(変更なし)
```

### Step D: CSRManager(serving) の rawRestClient を x509 に切り替え

現状: `CSRManager(rawRestClient: rawRestClient, ...)` はすでに `rawRestClient` を引数で受け取る。
bootstrap-mode=on なら rawRestClient がすでに x509 になっているため **CSRManager の変更は不要**。

### Step E: bootstrap-token-rbac.yaml 追加

`e2e/manifests/bootstrap-token-rbac.yaml`:

```yaml
# kubeadm が自動生成するが、明示的に apply する
# system:bootstrappers グループが client CSR を create できるよう
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: system:kanata-bootstrap
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: system:certificates.k8s.io:certificatesigningrequests:nodeclient
subjects:
  - kind: Group
    apiGroup: rbac.authorization.k8s.io
    name: system:bootstrappers:kubeadm:default-node-token
```

Note: kubeadm でクラスタを作った場合はこの ClusterRoleBinding が自動的に存在する。
kind は kubeadm ベースなので通常は不要だが、明示的に確認/apply する。

---

## 8. 残る壁と team-lead への確認依頼

1. **クラスタ実機確認**: Docker daemon + kind-kanata-m10 が起動していること。
   `kubectl --context kind-kanata-m10 get clusterroles | grep bootstrapper` で
   `system:certificates.k8s.io:certificatesigningrequests:nodeclient` が存在することを確認。

2. **bootstrap token 発行**: `kubectl --context kind-kanata-m10 exec -it kind-kanata-m10-control-plane -- kubeadm token create --ttl=0`
   または kubectl で kube-system に bootstrap token secret を直接 create。

3. **client CSR 自動承認の動作確認**: bootstrap token を bearer にして
   client CSR を手動で submit → csrapprover が自動承認するか確認。
   (e2e スクリプトには含めない、単発 kubectl/curl)

4. **Node Authorizer との競合確認**: node identity で apiserver にアクセスした場合、
   Node Authorizer が有効なら標準操作(nodes/pods/leases)は通るが、
   TokenReview/SubjectAccessReview は `kanata-node-extra` ClusterRole が必要。
   `e2e/manifests/kanata-node-rbac.yaml` が apply されているか。

---

## 9. services/endpointslices の Node Authorizer スコープ外確認(追記)

**結論: services も endpointslices(discovery.k8s.io/v1)も Node Authorizer スコープ外。RBAC 明示付与が必要。**

k8s 1.36.1 の `plugin/pkg/auth/authorizer/node/node_authorizer.go` を直接確認した結果:

```
// node_authorizer.go の switch requestResource のケース一覧(v1.36.1)
configmaps, secrets, pods, nodes, persistentvolumeclaims, persistentvolumes,
resourceclaims, volumeattachments, serviceaccounts, leases, csinodes,
resourceslices, podcertificaterequests
```

`services` と `endpointslices(discovery.k8s.io/v1)` は **いずれも case に存在しない**。
該当しないリソースは `DecisionNoOpinion`(deny 扱い)を返す。

**修正済み**: `e2e/manifests/kanata-node-rbac.yaml` に以下を追加。
- `services` (list/watch) — apiGroups: ""
- `endpointslices` (list/watch) — apiGroups: discovery.k8s.io

コメントも修正: 「Node Authorizer で足りる」という誤記を「Node Authorizer スコープ外」に更新。

**実機 can-i 確認**: クラスタが落ちていたため kubectl auth can-i での確認は未実施。
team-lead が kind-kanata-m10 を起動した際に以下で確認を推奨:
```bash
kubectl --context kind-kanata-m10 auth can-i list services \
  --as=system:node:<node> --as-group=system:nodes
# 期待: yes (kanata-node-rbac.yaml apply 後)、no (apply 前)
kubectl --context kind-kanata-m10 auth can-i list endpointslices.discovery.k8s.io \
  --as=system:node:<node> --as-group=system:nodes
# 期待: yes (kanata-node-rbac.yaml apply 後)、no (apply 前)
```

---

*Spike 06 完了(追記含む): auth-core が着手できる状態。*
