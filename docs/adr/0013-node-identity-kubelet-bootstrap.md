# ADR-0013 — Node Identity: Complete kubelet Bootstrap Flow

- Status: Accepted
- Date: 2026-06-16
- Deciders: mazrean

## Context

Through M10, kanata used `~/.kube/config` (the kind admin kubeconfig) for all apiserver access.
The credentials were for `kubernetes-admin` (CN=kubernetes-admin, O=system:masters),
which is not the actual kubelet identity.

### Root Problem Exposed in M11

When kubelet-csr-approver (postfinance/kubelet-csr-approver:v1.2.14) was deployed on real hardware in M11,
the kubelet-serving CSR submitted by kanata was **Denied**.

Approver logic: if `Spec.Username` (requestor) does not begin with `system:node:` → Denied.
Actual requestor: `kubernetes-admin` — CSRs were being submitted using the admin kubeconfig.

The manual approval script (`approve-csr.sh`) had concealed this identity lie.
Same root cause as the "manual approve is a fake PASS" issue in M9: **the approver's validation is correct**;
the problem was that kanata was using authentication not intended for production.

### The Bootstrap Flow a Real kubelet Follows

A production kubelet establishes its identity in this order:

1. Connect to the apiserver using a bootstrap token (system:bootstrappers group)
2. Submit a client CSR (signerName=`kubernetes.io/kube-apiserver-client-kubelet`,
   CN=`system:node:<node>`, O=`system:nodes`)
3. kube-controller-manager's csrapprover auto-approves → obtain node client cert
4. Use the node client cert (`system:node:<node>`) for subsequent apiserver access
5. Submit the serving CSR **with node identity** → requestor=`system:node:<node>` → approver approves

kanata was substituting admin identity for step 4 onward,
which the approver rejection exposed.

### Rejected Alternative: Continue with Admin Identity

Continuing to submit CSRs using the admin kubeconfig was rejected for the following reasons:

- Cannot satisfy kubelet-csr-approver's approval condition (requestor must begin with system:node:)
- Node Authorizer does not function (access to Node resources requires the system:node: group)
- Continuing to pass e2e with a fake identity that does not work in production clusters is equivalent to "fake PASS"

## Decision

Implement the **complete kubelet bootstrap flow** in M12.

### 1. client CSR Bootstrap

On startup, perform the following:

- Connect to the apiserver using a bootstrap token (issued via `kubeadm token create`)
- Submit the client CSR:
  - `signerName`: `kubernetes.io/kube-apiserver-client-kubelet`
  - `CN`: `system:node:<node>`
  - `O`: `system:nodes`
- Approval method: in e2e, `kube-controller-manager`'s csrapprover auto-approves
- Use the obtained node client cert for all subsequent apiserver access

Bootstrap failure is fail-fast. Silent fallback to the admin kubeconfig is prohibited
(same philosophy as M10's self-signed fallback prohibition: prevent fake PASS).

### 2. Component Init Strategy — Option A (re-init, no runtime swap)

After obtaining the node client cert, **init all components once using the node client (x509)**.
No method for swapping rawRestClient at runtime is implemented.

- After bootstrap (client CSR → node client cert) completes, init the following with the node client:
  `NodeController` / `PodController` / `CSRManager` (serving) /
  `KubeTokenReviewer` / `KubeSubjectAccessReviewer` / `ServiceProxyController`
- Flag: `--bootstrap-mode off|on` (default: off). Pass the bootstrap token via `--bootstrap-token`.
  When off, existing admin kubeconfig behavior is preserved (regression prevention).
- `RawRestClient` (`Sources/KanataCore/RawRestClient.swift`) has immutable authentication, so
  creating a new instance is the correct design. macOS requires MTELG (x509 is fatal with Network.framework).
- Approval path: path A (bootstrap token → kube-controller-manager csrapprover auto-approval) is confirmed.

### 3. Submit Serving CSR with Node Identity

Prepend the client CSR phase before `bootstrap()` in the existing `CSRManager`
(`Sources/KubeletServer/CSRManager.swift`). The serving CSR requestor becomes
`system:node:<node>`, which kubelet-csr-approver can approve directly.

### 4. Additional Node RBAC

The node identity lacks sufficient permissions from the standard Node Authorizer alone.
Apply a kanata-specific ClusterRole and ClusterRoleBinding in e2e.

**Native to Node Authorizer (confirmed on real hardware 2026-06-16, no additional RBAC needed):**
nodes (get/update status), leases (kube-node-lease), pods (list/watch/update status/delete),
events (create), serviceaccounts/token (create), services (list/watch),
certificatesigningrequests (create/get), tokenreviews (create), subjectaccessreviews (create)

**Operations requiring additional ClusterRole (confirmed on real hardware 2026-06-16):**
`endpointslices` (list/watch — EndpointSliceInformer; outside Node Authorizer scope; the only confirmed additional permission),
`nodes` (create — needed for initial Node registration; confirmed on real hardware that taint-bearing POST is permitted with node identity)

### 5. Fixes for Latent Bugs Exposed by Node Identity (Walls #5–#9)

Issues from M3–M11 that passed with admin identity but became visible under node identity + NodeRestriction/strict authorization.
All fixed in M12.

#### Wall #5 — NodeRestriction: Taint Modification Prohibited

A **separate layer** from Node Authorizer. It can block even when node identity is active.

- **NodeRestriction prohibits a node from modifying its own Node's taints**.
  Omitting the `spec.taints` field in a Node status PUT body is interpreted as deleting taints → `403 "not allowed to modify taints"`.
- **Fix**: preserve existing `spec.taints` verbatim in `NodeController.buildNodeStatusBody`.
- **virtual-kubelet taint is set at Node create time** (NodeRestriction permits taints in create).
- Passed with admin identity but became visible with node identity. All M1–M11 NodeStatus updates were regression candidates.

#### Wall #6 — SA Token Audience Mismatch (latent bug since M3)

- TokenManager was requesting tokens with a hardcoded audience of `kubernetes.io`, but this mismatched
  when a Pod volume specified no audience (= default).
- **Fix**: introduce `collectSATokenAudiences`; when the Pod spec audience is empty, pass an empty sentinel
  (TokenManager requests with the default audience when it receives the empty sentinel).
- Latent bug from M3, exposed by stricter authorization under node identity.

#### Walls #7–#9 — Final Design for Peer Cert Capture

mTLS peer cert capture failed with 4 approaches before being solved with a 5th.

**Failed approaches**:

1. Waiting for the `handshakeCompleted` event → fires before the handler enters the pipeline, missed
2. `handlerAdded` (HTTP1 level) → works for HTTP connections but not the WS connection handler
3. Parent channel lookup → Hummingbird's HTTP/WS does not use NIO parent-child channel structure
4. `additionalPeerCertificateVerificationCallback` → crashes on no-cert (auth-mode none) connections
   (because `_makeSSLServerHandler` assumes client cert REQUIRED)

**Adopted design (resolving walls #7–#9)**:

- `PeerCertCaptureTLSChannel`: a custom `ServerChildChannel` that wraps all connections' TLS
- `PeerCertCaptureHandler.channelRead` captures the cert:
  application data only flows after TLS handshake, so at `channelRead` time the cert is reliably available
- Store key is `remoteAddress` (unique per connection)
- Uses `optionalVerification`: no-cert connections do not crash

**Design notes**:
- `_makeSSLServerHandler` is not used (crashes assuming client cert REQUIRED)
- Serving cert hot-swap (`sslContextCallback` + `ServingCertHolder`) is preserved
- `--auth-mode none` (reviewer=nil) returns `.allow`, so peer cert is not needed and there is no regression

#### Wall #8 — SAR Authorization Attribute Mismatch

- Exec/logs and other authorization SARs were specifying `pods/log` and `pods/exec`, but
  `kube-apiserver-kubelet-client` (CN=`kube-apiserver-kubelet-client`,
  O=`system:kubelet-api-admin`) actually holds **`nodes/proxy`**, not `pods/*`.
- Confirmed via `kubectl auth can-i` on real hardware that `nodes/proxy` is correct.
- **Fix**: corrected authorization attributes in `websocketAttrs` etc. to `nodes/proxy`.

## Consequences

**Achievements in M12 (e2e-m12 T0–T5 all PASS, 275 unit tests PASS, --off mode regression clean)**:

- kubelet-csr-approver can now **auto-approve** serving CSRs (M11's Denied is resolved)
- All apiserver operations go through `system:node:<node>` identity, making them work in production clusters
- Bootstrap failure is fail-fast. No admin fallback = no fake PASS
- `--bootstrap-mode off` default means existing e2e-m1 through m11 remain green without modification (regression prevention)
- Fixed latent bugs from M3–M11 (walls #5–#9) exposed by node identity

**Facts exposed by node identity**:

- Admin identity was passing NodeRestriction loosely (body without taints was accepted)
- Fixed SA token audience was a latent bug since M3, exposed by strict authorization under node identity
- mTLS peer cert capture required 4 failed approaches before the design settled
- Authorization attribute mismatch (`pods/*` → `nodes/proxy`) was invisible with admin

**Confirmed minimal additional ClusterRole set (confirmed on real hardware 2026-06-16)**:

- `endpointslices` list/watch: confirmed on real hardware as outside Node Authorizer scope; the only true additional permission
- `nodes` create: needed for initial Node registration; confirmed on real hardware that taint-bearing POST is permitted with node identity
- Others (tokenreviews/SAR/CSR/services): confirmed on real hardware as native to Node Authorizer; no additional RBAC needed
  (the actual manifest `kanata-node-rbac.yaml` retains these for defense-in-depth, but they are logically unnecessary)
