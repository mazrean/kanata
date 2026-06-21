# ADR-0012 — kubelet-serving CSR Rotation + SubjectAccessReview Authorization (proving CSR value on a verification-enabled cluster)

- Status: Accepted
- Date: 2026-06-14
- Deciders: mazrean

## Context

Through M9, kanata's `:10250` (KubeletServer) had **self-signed TLS** + **401 rejection via TokenReview (unauthenticated rejection)**. Two items remained unaddressed.

1. **Self-signed serving certificate**. In production, the apiserver verifies kubelet serving certificates against the cluster CA via `--kubelet-certificate-authority`, so self-signed certificates cause TLS verification errors when `kubectl logs/exec` (apiserver proxy path) is used.  A kubelet-serving CSR must be submitted for the cluster CA to sign.
2. **Authorization limited to 401 only**. Any authenticated token could reach any endpoint; returning 403 ("authenticated but not authorized") was not possible.

When M9 was planned, CSR rotation was deferred to M10 for the following reason: "the current kind cluster has the apiserver configured without kubelet certificate verification, so even if CSR approval is tested, it cannot prove the CSR's value in e2e (i.e., the contrast that self-signed is rejected / CSR cert works). Manual `kubectl certificate approve` is equivalent to a false PASS" (user decision). The core of M10 is **enabling kind's verification and proving CSR value on real hardware**.

## Decision

### 1. kubelet-serving CSR Rotation (no self-signed fallback)

- `CSRManager` (actor): on startup, `bootstrap()` generates and POSTs a CSR, then polls (2s interval, 60s timeout) until an approved and signed certificate is retrieved. `run()` renews at 80% of the certificate lifetime.
- CSR contract: signerName=`kubernetes.io/kubelet-serving`, usages=["digital signature","server auth"], subject=`/O=system:nodes/CN=system:node:<node>`, SAN=`IP:<InternalIP>,IP:127.0.0.1,DNS:<node>`. The SAN IP must match the Node InternalIP (the address used by metrics-server and similar).
- **Bootstrap timeout fails the kanata startup**. Silent fallback to self-signed is prohibited (it silently breaks on verification-enabled clusters, producing false PASSes). On renewal failure only, the old certificate continues in use.

### 2. TLS Hot-Swap (zero-downtime certificate replacement)

- `ServingCertHolder` (`final class ... Sendable`): holds the serving certificate and supplies it to NIO at every TLS handshake. `update(cert:key:)` replaces it without a restart.
- swift-nio-ssl's `sslContextCallback` is a `@Sendable` **synchronous** closure (no `await`), so it cannot be implemented as an actor. Protect with `NIOLockedValueBox`. Return `NIOSSLContextConfigurationOverride`.

### 3. SubjectAccessReview Authorization (401 + 403)

- `KubeSubjectAccessReviewer` (actor): POST `/apis/authorization.k8s.io/v1/subjectaccessreviews`. **Separate actor, separate TTL (30s)** cache from TokenReview (10s TTL) (key = SHA256(user+groups+attrs)).
- `KubeletAuth`: add `.authorized(ResourceAttributesQuery)` to AuthPolicy. authenticated → SAR → allowed → `.allow`; denied → `.forbidden` (403). reviewer nil → `.allow` (regression guard).
- Per-endpoint policies: `/metrics/resource` → `get nodes/metrics`, `/containerLogs` → `get pods/log`.
- Add `groups: [String]` to `TokenAuthenticator`'s TokenReviewResult (for SAR user.groups resolution, backward-compatible).

### 4. Migration Strategy B (dedicated cluster isolation)

- Verification enablement is **isolated to the e2e-m10 dedicated cluster `kanata-m10`** (`e2e/kind/cluster-m10.yaml` adds `apiServer.extraArgs.kubelet-certificate-authority: /etc/kubernetes/pki/ca.crt` via `kubeadmConfigPatches`). **Existing `cluster.yaml`, existing e2e, and `kind-up` are untouched**.
- kanata defaults to `--csr-mode off` (self-signed) and `--auth-mode none` (no auth). `--auth-mode` accepts three values: `none` / `enforce` (TokenReview only, m9-compatible) / `rbac` (TokenReview + SAR). Existing e2e-m1 through m9 continue to pass on the no-verification cluster `kanata-dev` with off / legacy mode (regression prevention core).
- **extraArgs YAML format**: the kubeadm ClusterConfiguration that kind interprets defaults to **v1beta3 (map format)**. Write `kubelet-certificate-authority: <path>` as a map. To use the 1.31+ v1beta4 (list format `[]{name,value}`), explicitly specify `apiVersion: kubeadm.k8s.io/v1beta4`; passing a list without it causes `cannot unmarshal array into map[string]string`.

## Consequences

- **CSR value proven in e2e** (e2e-m10, verification-enabled cluster `kanata-m10`):
  - T2 (off, self-signed) → `kubectl logs` **fails** with `x509: certificate signed by unknown authority`.
  - T3 (on, CSR cert) → approval loop (script polling, approvals visible in logs) approves the pending CSR → controller-manager signs → kanata retrieves → `kubectl logs` **succeeds**.
  - This off→fail / on→succeed contrast is the CSR's value itself. Demonstrated with an automated loop (capable of detecting false PASSes), not manual approval.
- T4: TLS hot-swap confirmed with issuer=CN=kubernetes (kind CA). T5-T8: SAR 401/403/200 + logs 200/403 complete the authorization implementation.
- Regression: 228 unit tests + e2e-m7/m8/m9 remain green on the no-verification cluster with off defaults. metrics-server uses `--kubelet-insecure-tls` to connect directly to kanata (not via the apiserver proxy) and is unaffected by verification enablement.
- **Acceptance finding (context pollution)**: `make kind-up-m10` (kind create) rewrites current-context to `kind-kanata-m10`. The existing e2e launchd kanata plist has no `--kube-context` flag and connects to current-context, so running existing e2e after creating kanata-m10 connects to the wrong cluster and times out waiting for Node Ready. Restore current-context at the end of `kind-up-m10` (supplementary fix in this ADR).
- **Production difference**: kind's controller-manager does not auto-approve kubelet-serving CSRs (e2e uses script approval). Production assumes an approval controller (e.g. kubelet-csr-approver).
- M11 deferred: WebSocket (exec/attach/portForward) pre-authentication 401/403, `/var/run` + root daemonization, kubelet-csr-approver production deployment, SAR for exec/attach, strict notAfter parsing of CSR certificates + clock skew handling.
