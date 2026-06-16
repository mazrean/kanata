# ADR-0013 — node identity 化: 完全な kubelet bootstrap フロー

- Status: Accepted
- Date: 2026-06-16
- Deciders: mazrean

## Context

M10 まで kanata は `~/.kube/config`(kind admin kubeconfig)で全 apiserver アクセスをしていた。
credentials は `kubernetes-admin`(CN=kubernetes-admin, O=system:masters)であり、
これは実際の kubelet の identity ではない。

### M11 で露呈した根本問題

M11 で kubelet-csr-approver(postfinance/kubelet-csr-approver:v1.2.14)を実機デプロイした際、
kanata が提出した kubelet-serving CSR が **Denied** された。

approver のロジック: `Spec.Username`(requestor)が `system:node:` で始まらない → Denied。  
実際の requestor: `kubernetes-admin` — admin kubeconfig で CSR を出していたため。

手動承認スクリプト(`approve-csr.sh`)はこの identity の嘘を見逃していた。
M9 の「手動 approve は偽 PASS」と同根: **approver の検証が正当**であり、
kanata 側が本番想定でない認証を使っていたのが問題だった。

### 本物の kubelet が行う bootstrap フロー

本番の kubelet は以下の順序で identity を確立する:

1. bootstrap token(system:bootstrappers グループ)で apiserver に接続
2. client CSR(signerName=`kubernetes.io/kube-apiserver-client-kubelet`,
   CN=`system:node:<node>`, O=`system:nodes`)を提出
3. kube-controller-manager の csrapprover が自動承認 → node client cert 取得
4. node client cert(`system:node:<node>`)で apiserver アクセス
5. serving CSR を **node identity で**提出 → requestor=`system:node:<node>` → approver が承認

kanata は 4 以降に相当する部分を admin identity で代替しており、
これが approver の拒否で露呈した。

### 却下案: admin 継続

admin kubeconfig のまま CSR を提出し続ける選択肢は以下の理由で却下した。

- kubelet-csr-approver の承認条件(requestor が system:node: で始まる)を満たせない
- Node Authorizer が機能しない(system:node: グループでないと Node リソースへのアクセスが通らない)
- 本番クラスタで動かない偽 identity を e2e で合格させ続けることは「偽 PASS」と同質

## Decision

**完全な kubelet bootstrap フロー**を M12 で実装する。

### 1. client CSR bootstrap

起動時に以下を行う:

- bootstrap token(kubeadm で発行: `kubeadm token create`)を使って apiserver に接続
- client CSR を提出:
  - `signerName`: `kubernetes.io/kube-apiserver-client-kubelet`
  - `CN`: `system:node:<node>`
  - `O`: `system:nodes`
- 承認方式: e2e では `kube-controller-manager` の csrapprover が自動承認
- 取得した node client cert でその後の全 apiserver アクセスを行う

bootstrap 失敗はフェイルファースト。admin kubeconfig への暗黙フォールバックは禁止する
(M10 の自己署名フォールバック禁止と同じ哲学: 偽 PASS の防止)。

### 2. コンポーネント init 方式 — Option A(再 init・実行中差し替えなし)

node client cert 取得後、全コンポーネントを **node client(x509)で一度だけ init** する。
実行中に rawRestClient を差し替えるメソッドは実装しない。

- bootstrap(client CSR → node client cert 取得)完了後、以下を node client で init:  
  `NodeController` / `PodController` / `CSRManager`(serving) /  
  `KubeTokenReviewer` / `KubeSubjectAccessReviewer` / `ServiceProxyController`
- フラグ: `--bootstrap-mode off|on`(デフォルト off)。`--bootstrap-token` で bootstrap token を渡す。
  off の場合は既存の admin kubeconfig 動作を維持(回帰防止)。
- `RawRestClient`(`Sources/KanataCore/RawRestClient.swift`)は authentication が immutable のため
  新インスタンス生成が正しい設計。macOS は MTELG 必須(x509 は Network.framework 非対応で fatal)。
- 承認経路: 経路 A(bootstrap token → kube-controller-manager csrapprover 自動承認)で確定。

### 3. serving CSR を node identity で提出

既存 `CSRManager`(`Sources/KubeletServer/CSRManager.swift`)の `bootstrap()` 前に
client CSR フェーズを前置する。serving CSR 提出時の requestor が
`system:node:<node>` になり、kubelet-csr-approver がそのまま承認できる。

### 4. Node RBAC 追加

node identity では標準 Node Authorizer だけでは不足する権限がある。
kanata 専用 ClusterRole と ClusterRoleBinding を e2e で apply する。

**Node Authorizer ネイティブ(実機確認済 2026-06-16、追加 RBAC 不要):**  
nodes(get/update status)、leases(kube-node-lease)、pods(list/watch/update status/delete)、
events(create)、serviceaccounts/token(create)、services(list/watch)、
certificatesigningrequests(create/get)、tokenreviews(create)、subjectaccessreviews(create)

**追加 ClusterRole が必要な操作(実機確認済 2026-06-16):**  
`endpointslices`(list/watch — EndpointSliceInformer。Node Authorizer 対象外。唯一の確定追加権限)、
`nodes`(create — 初回 Node 登録。taint 付き POST が node identity で許可されることを実機確認)

### 5. node identity が炙り出した潜在バグの修正(壁#5〜#9)

admin identity では通っていたが node identity + NodeRestriction/strict 認可で顕在化した M3〜M11 の潜在問題。
いずれも M12 で修正済み。

#### 壁#5 — NodeRestriction: taint 改変禁止

Node Authorizer とは **別レイヤ**の admission plugin。node identity が有効でも弾くケースがある。

- **NodeRestriction はノードが自分の Node の taint を改変することを禁じる**。
  Node status PUT body に `spec.taints` フィールドを含めない = taint 削除と解釈 → `403 "not allowed to modify taints"`。
- **修正**: `NodeController.buildNodeStatusBody` で既存 `spec.taints` を verbatim 保持して送る。
- **virtual-kubelet taint は Node create 時に設定する**(NodeRestriction は create の taint を許可)。
- admin identity では通っていたが node identity で顕在化。M1〜M11 の全 NodeStatus 更新が回帰対象だった。

#### 壁#6 — SA token audience 不一致(M3 以来の潜在バグ)

- TokenManager が `kubernetes.io` 固定 audience でトークンを要求していたが、
  Pod volume の audience 指定が空(=デフォルト)の場合と不一致。
- **修正**: `collectSATokenAudiences` を導入し、Pod spec の audience が空なら空 sentinel を渡す
  (TokenManager が空 sentinel を受け取ったらデフォルト audience で要求)。
- node identity で認可が厳格化されたことで露呈した M3 からの潜在バグ。

#### 壁#7〜#9 — peer cert capture の最終設計

mTLS peer cert capture は 4 方式が失敗し、5 方式目で解決した。

**失敗した 4 方式**:

1. `handshakeCompleted` イベント待ち → handler が pipeline に入る前に発火、取りこぼし
2. `handlerAdded`(HTTP1 レベル)→ HTTP 接続は取れるが WS 接続の handler に居ない
3. parent channel lookup → Hummingbird の HTTP/WS は NIO 親子チャネル構造でない
4. `additionalPeerCertificateVerificationCallback` → no-cert(auth-mode none)接続でクラッシュ
   (`_makeSSLServerHandler` は client cert REQUIRED 前提のため)

**採用した設計(壁#7〜#9 の解決)**:

- `PeerCertCaptureTLSChannel`: custom `ServerChildChannel` で全接続の TLS を wrap する
- `PeerCertCaptureHandler.channelRead` で cert を capture:
  アプリデータは TLS handshake 後にしか流れないため、`channelRead` 時点では cert が確実に取得できる
- store キーは `remoteAddress`(接続ごとに一意)
- `optionalVerification` を使用: no-cert 接続でもクラッシュしない

**設計上の注記**:
- `_makeSSLServerHandler` は使わない(client cert REQUIRED 前提でクラッシュする)
- serving cert hot-swap(`sslContextCallback` + `ServingCertHolder`)は温存
- `--auth-mode none`(reviewer=nil)は `.allow` を返すので peer cert 不要のまま回帰なし

#### 壁#8 — SAR 認可属性の不一致

- exec/logs 等の認可 SAR で `pods/log`・`pods/exec` を指定していたが、
  apiserver の `kube-apiserver-kubelet-client`(CN=`kube-apiserver-kubelet-client`,
  O=`system:kubelet-api-admin`)が持つのは **`nodes/proxy`** であり `pods/*` ではない。
- `kubectl auth can-i` の実機確認で `nodes/proxy` が正しいと実証。
- **修正**: `websocketAttrs` 等の認可属性を `nodes/proxy` に訂正。

## Consequences

**M12 で達成したこと(e2e-m12 T0〜T5 全 PASS・ユニット 275 PASS・off モード回帰クリーン)**:

- kubelet-csr-approver が serving CSR を **自動承認**できるようになった(M11 の Denied が解消)
- 全 apiserver 操作が `system:node:<node>` identity 経由になり、本番クラスタでも動作する
- bootstrap 失敗時はフェイルファースト。admin フォールバック禁止 = 偽 PASS なし
- `--bootstrap-mode off` デフォルトにより既存 e2e-m1〜m11 は無改変で緑を維持(回帰防止)
- node identity が炙り出した M3〜M11 の潜在バグ(壁#5〜#9)を修正済み

**node identity が炙り出した事実**:

- admin identity は NodeRestriction を緩く通していた(taint なし body でも通過)
- SA token audience 固定は M3 からの潜在バグ。node identity の厳格な認可で露呈
- mTLS peer cert capture は 4 方式が失敗してから設計が固まる問題だった
- apiserver の認可属性(`pods/*` → `nodes/proxy`)は admin では見えなかった不一致

**追加 ClusterRole の確定最小セット(実機確認済 2026-06-16)**:

- `endpointslices` list/watch: Node Authorizer 対象外と実機確認。唯一の真の追加権限
- `nodes` create: 初回 Node 登録に必要。taint 付き POST が node identity で許可されることを実機確認
- その他(tokenreviews/SAR/CSR/services): Node Authorizer ネイティブと実機確認。追加 RBAC 不要
  (実 manifest `kanata-node-rbac.yaml` は defense-in-depth でこれらを保持するが論理的には不要)
