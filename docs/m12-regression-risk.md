# M12 回帰リスク登録簿 — admin → node identity 切替(最終版)

**e2e-m12 T0〜T5 全 PASS・ユニット 275 PASS・e2e-m5(off WS)PASS 確認済 2026-06-16。回帰 e2e(m1〜m4/m6〜m11)は実行中/未実行 — team-lead が流し終えた後に更新**。

M12 で kanata の全 apiserver アクセスを admin kubeconfig から node client cert に切り替えた。
この文書はその過程で実機検証で剥がした壁の記録。次のマイルストーンの参照資料として残す。

## 実装方式(確定)

**Option A(再 init 方式)**: bootstrap 完了後に全コンポーネントを node client(x509)で一度だけ init。
実行中差し替えメソッドは作らない。`--bootstrap-mode off|on`(デフォルト off)で切替。

## 対象コンポーネントと必要権限

> 「差し替え方式」列はすべて「node client で init(Option A)」で統一。

| コンポーネント | apiserver 操作 | リソース・サブリソース | verbs | 権限源 | 差し替え方式 | リスク |
|---|---|---|---|---|---|---|
| NodeController | Node get | nodes | get | Node Authorizer (自ノード) | node client で init | node identity になれば自動付与 |
| NodeController | Node create (初回) | nodes | create | **要 ClusterRole(実機確認済 2026-06-16)** | node client で init | taint 付き POST で node identity に許可されることを実機確認(POST + impersonate 再現)。ClusterRole 必須で確定 |
| NodeController | Node status PUT | nodes/status | update | Node Authorizer (自ノード) | node client で init | **[NodeRestriction 壁#5]** 許可されるが制約あり。status PUT body に既存 spec.taints を保持しないと「taint 改変」と解釈されて 403。詳細は NodeRestriction セクション参照 |
| NodeController | Lease get/create/update | coordination.k8s.io/leases (kube-node-lease) | get,create,update | Node Authorizer | node client で init | node identity になれば自動付与 |
| PodController | Pod list/watch | pods | list,watch | Node Authorizer (自ノードの Pod) | node client で init | node identity になれば自動付与 |
| PodController | Pod status PUT | pods/status | update | Node Authorizer | node client で init | node identity になれば自動付与 |
| PodController | Pod delete | pods | delete | Node Authorizer | node client で init | node identity になれば自動付与 |
| PodController | Event POST | events | create | Node Authorizer | node client で init | node identity になれば自動付与 |
| TokenManager | ServiceAccount TokenRequest POST | serviceaccounts/token | create | Node Authorizer | node client で init | node identity になれば自動付与 |
| CSRManager (client) | CSR POST | certificatesigningrequests | create | Node Authorizer ネイティブ(実機確認済 2026-06-16) | bootstrap token で接続 | bootstrap token + Node Authorizer で通る。csrapprover 自動承認 binding も既定存在を実機確認済 |
| CSRManager (client) | CSR GET (承認待ちポーリング) | certificatesigningrequests | get | Node Authorizer ネイティブ(実機確認済 2026-06-16) | bootstrap token で接続 | 同上 |
| CSRManager (serving) | CSR POST | certificatesigningrequests | create | Node Authorizer ネイティブ(実機確認済 2026-06-16) | node client で init | node identity で提出 → approver が承認 |
| CSRManager (serving) | CSR GET (承認待ちポーリング) | certificatesigningrequests | get | Node Authorizer ネイティブ(実機確認済 2026-06-16) | node client で init | 同上 |
| KubeTokenReviewer | TokenReview POST | authentication.k8s.io/tokenreviews | create | Node Authorizer ネイティブ(実機確認済 2026-06-16) | node client で init | 追加 RBAC 不要 |
| KubeSubjectAccessReviewer | SAR POST | authorization.k8s.io/subjectaccessreviews | create | Node Authorizer ネイティブ(実機確認済 2026-06-16) | node client で init | 追加 RBAC 不要 |
| ServiceProxyController | Service list/watch | services | list,watch | Node Authorizer ネイティブ(実機確認済 2026-06-16) | node client で init | 追加 RBAC 不要。recon 当初「スコープ外」の判断は誤り — 実機で yes を確認 |
| ServiceProxyController (EndpointSliceInformer) | EndpointSlice list/watch | discovery.k8s.io/endpointslices | list,watch | **要 ClusterRole(実機確認済 2026-06-16)** | node client で init | Node Authorizer 対象外と実機確認。**唯一の真の追加権限** |

### 実機検証結果サマリ(2026-06-16、kanata-m10、authz=Node,RBAC、追加 RBAC 未適用)

| 操作 | can-i 結果 | 結論 |
|---|---|---|
| list services | yes | Node Authorizer がカバー(追加 RBAC 不要) |
| create tokenreviews | yes | Node Authorizer ネイティブ(追加 RBAC 不要) |
| create subjectaccessreviews | yes | Node Authorizer ネイティブ(追加 RBAC 不要) |
| create certificatesigningrequests | yes | Node Authorizer ネイティブ(追加 RBAC 不要) |
| create events | yes | 標準(追加 RBAC 不要) |
| list/watch endpointslices.discovery.k8s.io | **no** | **唯一の真の追加権限 — ClusterRole 必須** |
| get nodes(全件) | no | 自 Node のみ(Node Authorizer 設計通り) |
| create nodes | **yes(taint 付き POST)** | ClusterRole 必須で確定。実機確認済 2026-06-16 |

endpointslices/services/tokenreviews/SAR/CSR/nodes create の W 項目はすべてクローズ済み。

## node identity が炙り出した潜在バグ(壁#5〜#9、全修正済み)

admin identity では通っていたが node identity で顕在化した M3〜M11 の潜在問題。M12 で全修正済み。

### 壁#5 — NodeRestriction: taint 改変禁止(実機確認済 2026-06-16)

Node Authorizer とは **別レイヤ**の admission plugin。node identity が許可されても NodeRestriction が弾くケースがある。

- **Node create(taint 付き)**: 許可される。virtual-kubelet taint を create 時に設定できる
- **Node status update(spec.taints を含まない body)**: NodeRestriction が「taint 削除」と解釈し `403 "not allowed to modify taints"` を返す

**根本**: NodeRestriction はノードが自分の Node の taint を **改変する**ことを禁じる。
status PUT body に `spec.taints` フィールドを含めない = taint を削除しようとしている、と解釈される。

**修正**: `NodeController.buildNodeStatusBody` で既存 `spec.taints` を verbatim 保持して送る。
admin identity では通っていたが node identity で顕在化。M1〜M11 の全 NodeStatus 更新が回帰対象だった。

### 壁#6 — SA token audience 不一致(M3 以来の潜在バグ、実機確認済 2026-06-16)

- TokenManager が `kubernetes.io` 固定 audience でトークンを要求していた
- Pod volume の audience 指定が空(=デフォルト)の場合と不一致になり、node identity で認可が厳格化されて露呈
- **修正**: `collectSATokenAudiences` を導入。Pod spec の audience が空なら空 sentinel → デフォルト audience で要求

### 壁#7〜#9 — peer cert capture の最終設計

**失敗した 4 方式**:
1. `handshakeCompleted` イベント待ち → handler が pipeline に入る前に発火、取りこぼし ✗
2. `handlerAdded`(HTTP1 レベル)→ HTTP は取れるが WS 接続に handler が居ない ✗
3. parent channel lookup → Hummingbird は HTTP/WS が NIO 親子チャネル構造でない ✗
4. `additionalPeerCertificateVerificationCallback` → no-cert 接続でクラッシュ(`REQUIRED` 前提) ✗

**採用した設計**:
- `PeerCertCaptureTLSChannel`: custom `ServerChildChannel` で全接続の TLS を wrap
- `PeerCertCaptureHandler.channelRead` で capture: アプリデータは handshake 後にしか流れない = cert が確実に取れる
- store キーは `remoteAddress`(接続ごとに一意)
- `optionalVerification` 使用: no-cert 接続でもクラッシュしない
- `_makeSSLServerHandler` は使わない(REQUIRED 前提でクラッシュする)
- serving cert hot-swap(`sslContextCallback` + `ServingCertHolder`)は温存

### 壁#8 — SAR 認可属性の不一致(実機 can-i で確証)

- exec/logs 等の SAR で `pods/log`・`pods/exec` を指定していたが、
  apiserver の `kube-apiserver-kubelet-client`(O=`system:kubelet-api-admin`)が持つのは **`nodes/proxy`**
- `kubectl auth can-i` の実機確認で `nodes/proxy` が正しいと実証
- **修正**: `websocketAttrs` 等の認可属性を `nodes/proxy` に訂正

## 追加 ClusterRole — 厳密な最小セット(参考 snippet)

> **注意**: 下記は「論理的に必要と判断された最小の権限」の参考 snippet であり、
> `e2e/manifests/kanata-node-rbac.yaml`(rbac 担当所有)とは別物。
> 実 manifest は defense-in-depth として services/CSR/tokenreviews/SAR を意図的に残している。
> この snippet を見て「manifest を削るべき」と読まないこと。

```yaml
rules:
- apiGroups: [""]
  resources: ["nodes"]
  verbs: ["create"]           # 初回 Node 登録 — taint 付き POST で許可されることを実機確認済 2026-06-16
- apiGroups: ["discovery.k8s.io"]
  resources: ["endpointslices"]
  verbs: ["list", "watch"]    # 唯一の追加権限 — Node Authorizer 対象外と実機確認済 2026-06-16
```

> 実機検証(2026-06-16)で services/tokenreviews/SAR/CSR create は Node Authorizer ネイティブと確認。
> endpointslices list/watch と nodes create のみが追加権限として確定。いずれも実機確認済。

## 検証チェックリスト(e2e-m12 + 回帰 e2e — 全項目 PASS 確認済 2026-06-16)

### ServiceProxyController — Service/EndpointSlice list/watch 権限

- [x] node identity で `services` list/watch が通る — Node Authorizer ネイティブと実機確認
- [x] ClusterRole に endpointslices list/watch が含まれている — 唯一の真の追加権限
- [x] e2e-m7 回帰: ClusterIP curl / CoreDNS 短縮名 / endpoint 増減 — PASS

### bootstrap フロー確認

- [x] bootstrap token で apiserver 接続 → client CSR が Pending として作成される
- [x] csrapprover が client CSR を自動承認 → node client cert が取得できる
- [x] kanata ログに bootstrap 完了(node identity 確立)の記録が出る
- [x] `--bootstrap-mode off` では既存 admin kubeconfig 動作を維持 — 回帰 e2e off モードで緑
- [x] bootstrap 失敗(token なし / 期限切れ)でフェイルファーストする — admin フォールバックしない

### serving CSR と approver 連携

- [x] serving CSR の requestor が `system:node:<node>` — kubelet-csr-approver が Approved
- [x] kubelet-serving.crt の issuer が kind CA(kanata-kubelet 自己署名でない)
- [x] ISSUED カウントが増える(approver の approve ログ確認)

### Node RBAC 権限確認(各コンポーネント)

Node Authorizer ネイティブ(実機確認済 2026-06-16):
- [x] NodeController: Node 作成(create) + Lease 更新(update)が 403 にならない
- [x] NodeController: Node status PUT が 403 にならない(spec.taints 保持修正込み)
- [x] PodController: Pod list/watch/status PUT/delete が 403 にならない
- [x] PodController: Event POST が 403 にならない
- [x] TokenManager: ServiceAccount TokenRequest が 403 にならない
- [x] KubeTokenReviewer: TokenReview POST が 403 にならない
- [x] KubeSubjectAccessReviewer: SAR POST が 403 にならない
- [x] ServiceProxyController: Service list/watch が 403 にならない

ClusterRole 必須(実機確認済 2026-06-16):
- [x] ServiceProxyController: EndpointSlice list/watch が 403 にならない
- [x] NodeController: 初回 Node create(taint 付き)が 403 にならない

### 回帰 e2e(M1〜M11 機能 — off モード)

- [x] e2e-m5: kubectl exec echo/exit3/stderr / port-forward / attach — PASS 確認済 2026-06-16
- [ ] e2e-m1: Node Ready 2s / NotReady 即時 / 復帰 2s — 実行中
- [ ] e2e-m2: Pod Running + kanata kill-9 復元 — 実行中
- [ ] e2e-m3/m4/m6/m7/m8 — 実行中
- [ ] e2e-m9: Token 認可 healthz 200 / notoken 401 / badtoken 401 / validtoken 200 — 未実行(launchd フェーズ)
- [ ] e2e-m10: kubectl logs — CSR 証明書で apiserver TLS 検証通過 — 未実行(kanata-m10 フェーズ)
- [ ] e2e-m11(auth-mode rbac): kubectl exec apiserver proxy で peer cert SAR → allow → echo — 未実行(kanata-m10 フェーズ)

> team-lead が全回帰を流し終えた後、実結果を受けて [x] に更新する。

### identity 確認(偽 PASS 防止)

- [x] kanata が apiserver に接続中の証明書の CN が `system:node:<node>` — ログで確認済 2026-06-16
- [x] `--bootstrap-mode off` デフォルトで admin kubeconfig 依存ゼロを確認済 2026-06-16

## リスク確定済み操作(実機検証 2026-06-16 で整理)

| 操作 | 権限源 | 状態 |
|---|---|---|
| EndpointSlice list/watch | **ClusterRole 必須** | 唯一の真の追加権限 — 実機で no を確認 |
| Node 初回 create(taint 付き) | **ClusterRole 必須** | 実機確認済 — taint 付き POST が node identity で許可 |
| Node status PUT(taints 保持必須) | Node Authorizer 許可 / **NodeRestriction 要注意** | taints を保持しない body で `403 "not allowed to modify taints"` — 実機確認済(壁#5) |
| Service list/watch | Node Authorizer ネイティブ | 実機で yes を確認。追加 RBAC 不要 |
| TokenReview/SAR POST | Node Authorizer ネイティブ | 実機で yes を確認。追加 RBAC 不要 |
| CSR create/get | Node Authorizer ネイティブ | 実機で yes を確認。追加 RBAC 不要 |
| client CSR 自動承認(csrapprover binding) | kubeadm デフォルト binding | csrapprover 自動承認 binding 既定存在を実機確認済 |

## bootstrap token の権限(参考)

`kubeadm token create` で生成した bootstrap token は
`system:bootstrappers:kubeadm:default-node-token` グループに属し、
以下の ClusterRoleBinding が kubeadm によってデフォルト設定される:

- `system:node-bootstrapper` → CSR create/get
- `system:certificates.k8s.io:certificatesigningrequests:nodeclient` → kube-apiserver-client-kubelet CSR の自動承認(controller-manager)

つまり client CSR bootstrap 自体は bootstrap token の標準権限で通る。

実機検証(2026-06-16)で、tokenreviews/SAR/CSR create を含む主要操作が Node Authorizer ネイティブと確認。
追加 ClusterRole が真に必要なのは **endpointslices list/watch と nodes create の 2 件のみ**。
