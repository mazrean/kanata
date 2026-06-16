# M12 完了時の memory 更新草案

M12 が完了した際に team-lead が各 memory ファイルに追記する内容の草案。
実際の書き込みは team-lead が行う。

---

## kanata-project-decisions.md への追記

M10 完了の記録の後に以下を追加:

```
M12 完了(2026-06-XX、commit XXXXXXX): node identity 化 — 完全な kubelet bootstrap フロー。
M11 で kubelet-csr-approver が admin requestor の serving CSR を Denied したのを機に、
kanata の全 apiserver アクセスを admin kubeconfig → node client cert に切り替えた。
bootstrap フロー: bootstrap token → client CSR(kubernetes.io/kube-apiserver-client-kubelet)
→ csrapprover 自動承認 → node client cert → 全コンポーネント差し替え → serving CSR を
node identity で提出 → approver 承認。追加 ClusterRole(system:kanata 相当)で
TokenReview/SAR/Service list/Node create 等 Node Authorizer 対象外の権限を付与。
bootstrap 失敗はフェイルファースト(admin フォールバック禁止)。ADR-0013。
e2e-m12: kanata-m10 クラスタで approver 自動承認フロー実証 + 回帰 e2e-m1/m2/m5/m7/m9/m10/m11 全緑。
```

M12 の重要知見(M11 以降の分量に合わせて追記):

```
M12 の重要知見(非自明・再利用価値): (1) **Node Authorizer は既存 Node の操作のみ対象**。
初回 Node 登録(create)は Node Authorizer で通らず ClusterRole 必須。(2) **Service list/watch
は Node Authorizer スコープ外** — ServiceProxyController 用に ClusterRole 追加が必要。
(3) TokenReview/SAR POST は kubelet 本来の操作でなく Node Authorizer 対象外。
(4) **bootstrap token(system:bootstrappers)は kubeadm デフォルトで CSR create/get 権限あり**
— client CSR bootstrap 自体は追加 RBAC 不要。node cert 取得後の操作に追加 ClusterRole が要る。
(5) RawRestClient は authentication が immutable → node cert 取得後は全コンポーネントで
新インスタンス生成が必要(updateRawRestClient 的インジェクション or 再生成)。
(6) macOS は MTELG 必須(x509 client cert は Network.framework 非対応 fatal — M1 既知)。
```

---

## kanata-m12-node-identity.md への追記

ファイル末尾に追加:

```
## M12 実装結果(2026-06-XX)

- bootstrap フロー実装完了: client CSR → node client cert → 全 RawRestClient 差し替え → serving CSR(node identity)
- 追加 ClusterRole: nodes/create, services/list/watch, CSR create/get, tokenreviews/create, subjectaccessreviews/create
- e2e-m12 全 PASS: approver 自動承認 T1〜T5 + 回帰 e2e-m1〜m11
- kubelet-csr-approver が serving CSR を Approved にすることを実機確認(M11 の Denied が解消)
- commit: XXXXXXX
```

---

## kanata-m11-status.md への追記

「次の一手」セクションを以下に更新:

```
## M11 → M12 完了状態(2026-06-XX)

M11: mTLS 本実装(KubeletAuth.authorize に peer cert 分岐)完了、e2e-m11 全 PASS、commit XXXXXXX。
M12: node identity 化完了、commit XXXXXXX。ADR-0013。
kanata は kubelet bootstrap フローを完全実装し、本番クラスタ(GKE/EKS 等)でも
node identity で動作可能な状態になった。
```
