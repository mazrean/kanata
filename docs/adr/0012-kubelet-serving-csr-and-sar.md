# ADR-0012 — kubelet-serving CSR ローテ + SubjectAccessReview 認可(検証有効クラスタで CSR の価値を実証)

- Status: Accepted
- Date: 2026-06-14
- Deciders: mazrean

## Context

M9 までで kanata の :10250(KubeletServer)は **自己署名 TLS** + **TokenReview による 401(未認証拒否)** を備えた。しかし 2 点が未達だった。

1. **serving 証明書が自己署名**。本番の apiserver は `--kubelet-certificate-authority` で kubelet の serving 証明書をクラスタ CA で検証するため、自己署名では `kubectl logs/exec`(apiserver proxy 経由)が TLS 検証エラーで拒否される。kubelet-serving CSR でクラスタ CA に署名させる必要がある。
2. **認可が 401 のみ**。authenticated なトークンであれば任意のエンドポイントを叩けてしまい、「認証済みだが認可されない」= 403 を返せない。

M9 計画時、CSR ローテは「現行 kind クラスタは apiserver が kubelet 証明書を検証しない設定なので、CSR を承認しても e2e でその価値(自己署名は拒否される / CSR 証明書なら通る、の対比)を証明できない。手動 `kubectl certificate approve` は偽 PASS と同質」という理由で M10 に繰り延べた(ユーザー判断)。M10 の核心は **kind の検証を有効化して CSR の価値を実機で実証する**ことにある。

## Decision

### 1. kubelet-serving CSR ローテ(自己署名フォールバック禁止)

- `CSRManager`(actor): 起動時に `bootstrap()` で CSR を生成・POST し、承認・署名された証明書を取得(2s ポーリング、60s timeout)。`run()` で有効期限の 80% で更新。
- CSR 契約: signerName=`kubernetes.io/kubelet-serving`、usages=["digital signature","server auth"]、subject=`/O=system:nodes/CN=system:node:<node>`、SAN=`IP:<InternalIP>,IP:127.0.0.1,DNS:<node>`。SAN の IP は Node InternalIP(= metrics-server 等の到達先)と一致させる。
- **bootstrap timeout は kanata 起動を fail させる**。自己署名への暗黙フォールバックは禁止する(検証有効クラスタで静かに壊れ、偽 PASS を生むため)。更新失敗時のみ旧証明書を継続使用。

### 2. TLS hot-swap(無停止証明書差替)

- `ServingCertHolder`(`final class ... Sendable`): serving 証明書を保持し、TLS handshake ごとに NIO へ供給。`update(cert:key:)` で再起動なしに差し替える。
- swift-nio-ssl の `sslContextCallback` は `@Sendable` **同期**クロージャ(await 不可)のため actor では実装できない。`NIOLockedValueBox` で保護する。`NIOSSLContextConfigurationOverride` を返す。

### 3. SubjectAccessReview 認可(401 + 403)

- `KubeSubjectAccessReviewer`(actor): POST `/apis/authorization.k8s.io/v1/subjectaccessreviews`。TokenReview(10s TTL)とは**別 actor・別 TTL(30s)**キャッシュ(キー=SHA256(user+groups+attrs))。
- `KubeletAuth`: AuthPolicy に `.authorized(ResourceAttributesQuery)` を追加。authenticated → SAR → allowed なら `.allow`、denied なら `.forbidden`(403)。reviewer nil → `.allow`(回帰)。
- エンドポイント別ポリシー: `/metrics/resource` → `get nodes/metrics`、`/containerLogs` → `get pods/log`。
- `TokenAuthenticator` の TokenReviewResult に `groups: [String]` を追加(SAR の user.groups 解析、後方互換)。

### 4. 移行戦略 B(専用クラスタ隔離)

- 検証有効化は **e2e-m10 専用クラスタ `kanata-m10`** に隔離(`e2e/kind/cluster-m10.yaml` に `kubeadmConfigPatches` で `apiServer.extraArgs.kubelet-certificate-authority: /etc/kubernetes/pki/ca.crt` を追加)。**既存 `cluster.yaml`・既存 e2e・`kind-up` は無改変**。
- kanata のデフォルトは `--csr-mode off`(自己署名)・`--auth-mode none`(無認証)。`--auth-mode` は `none`/`enforce`(TokenReview のみ=m9 互換)/`rbac`(TokenReview+SAR)の 3 値。既存 e2e-m1〜m9 は検証なしクラスタ `kanata-dev` 上で off / 旧来モードのまま緑を維持する(回帰防止の核)。
- **extraArgs の YAML 形式**: kind が解釈する kubeadm ClusterConfiguration はデフォルト **v1beta3(map 形式)**。`kubelet-certificate-authority: <path>` と map で書く。1.31+ の v1beta4(list 形式 `[]{name,value}`)を使うには `apiVersion: kubeadm.k8s.io/v1beta4` の明示が必要で、未指定で list を渡すと `cannot unmarshal array into map[string]string` で失敗する。

## Consequences

- **CSR の価値が e2e で実証された**(e2e-m10、検証有効クラスタ `kanata-m10`):
  - T2(off, 自己署名)→ `kubectl logs` が `x509: certificate signed by unknown authority` で**失敗**。
  - T3(on, CSR 証明書)→ approve ループ(スクリプトポーリング、ログで承認が追える)が Pending CSR を承認 → controller-manager が署名 → kanata が取得 → `kubectl logs` が**成功**。
  - この off→失敗 / on→成功 の対比が CSR の価値そのもの。手動 approve ではなく自動ループ(偽 PASS 検出可能)で示した。
- T4: issuer=CN=kubernetes(kind CA)で TLS hot-swap を確認。T5-T8: SAR 401/403/200 + logs 200/403 で認可を完成。
- 回帰: ユニット 228 + e2e-m7/m8/m9 が off デフォルト・検証なしクラスタで緑を維持。metrics-server は `--kubelet-insecure-tls` で kanata に直接接続するため検証有効化の影響を受けない(apiserver proxy 経由でないため)。
- **検収知見(context 汚染)**: `make kind-up-m10`(kind create)は current-context を `kind-kanata-m10` に書き換える。既存 e2e の launchd kanata は plist に `--kube-context` を持たず current-context に接続する設計のため、kanata-m10 作成後に既存 e2e を素で流すと誤ったクラスタに接続して Node Ready タイムアウトで FAIL する。`kind-up-m10` の末尾で current-context を復元する(本 ADR の付随修正)。
- **本番との差異**: kind の controller-manager は kubelet-serving CSR を自動承認しない(e2e はスクリプト承認)。本番は承認コントローラ(kubelet-csr-approver 等)を前提とする。
- M11 繰延: WebSocket(exec/attach/portForward)の事前 401/403、`/var/run` + root daemon 化、kubelet-csr-approver 本番デプロイ、exec/attach への SAR、CSR 証明書の notAfter 厳密パース + clock skew 対応。
