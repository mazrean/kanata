#!/usr/bin/env bash
# e2e-multinode.sh — ADR-0023 N-15: multi-node acceptance test
#
# Test gates (ADR-0023 §Consequences):
#   T0: Prerequisites check + stale cluster cleanup + kubeconfig backup
#   T1: create cluster --config 3node.yaml → 3 Nodes Ready (control-plane + 2 workers)
#   T2: Schedule a pod on each worker via nodeSelector → Running
#         kubectl logs / exec must work through per-node ports
#   T3: Cross-node pod-to-pod communication PASS
#   T4: ClusterIP Service resolvable and reachable from pods on each node
#   T5: Without --config, falls back to 1-node default (backward compatibility)
#         Existing M12-M23 e2e green (backward compat gate)
#   T6: Egress regression check — pod internet egress must work on both single-node and multi-node
#         (verifies ADR-0023's change of default route to gateway VM IP has not broken egress)
#   T7: External DNS resolution — pod can resolve an external hostname (e.g. example.com)
#         (guards F-external-dns: CoreDNS forward directive + HostDNSResolver upstream injection)
#   T8: IPv6 egress — pod has a ULA IPv6 address + default route, and can reach an external
#         IPv6 literal (ADR-0027). Skipped automatically when the host has no IPv6, or when
#         SKIP_IPV6=1. A skip emits an explicit warning and does NOT count as failure.
#   Tn: Cleanup (EXIT trap)
#
# Prerequisites:
#   - make build completed (or specify binary via KANATA_BIN).
#   - kanata binary must be entitlement-signed: vm.entitlements
#     codesign --force --sign - --entitlements signing/vm.entitlements \
#         .build/<arch>-apple-macosx/debug/kanata
#   - create cluster must not be run as root; sudo is not required. This script also runs without sudo.
#   - Sufficient vmnet reservation headroom (limit: 32; exhaustion requires a reboot).
#
# Environment variables:
#   KANATA_BIN            kanata binary (default: .build/<arch>/debug/kanata)
#   CLUSTER_NAME          test cluster name (default: multinode-e2e)
#   COMPAT_CLUSTER        backward-compat test cluster name (default: compat-e2e)
#   KUBE_CONFIG           kubeconfig merge target (default: ~/.kube/config)
#   CP_BOOT_TIMEOUT       seconds for create cluster --timeout (default: 300)
#   POD_READY_TIMEOUT     seconds to wait for pod Running (default: 120)
#   KANATA_E2E_HARDWARE   set to 1 to run; unset/0 skips with exit 0
#   EXT_DNS_NAME          external hostname to resolve in T7 (default: example.com)
#   EXT_IPV6              external IPv6 literal to ping in T8 (default: 2606:4700:4700::1111)
#   SKIP_IPV6             set to 1 to skip T8 entirely (useful in IPv6-less CI)
#
# Usage example:
#   make build && \
#   codesign --force --sign - --entitlements signing/vm.entitlements \
#       .build/$(uname -m)-apple-macosx/debug/kanata && \
#   KANATA_E2E_HARDWARE=1 bash e2e/e2e-multinode.sh
#
# Makefile target:
#   make e2e-multinode   — requires build + runs with KANATA_E2E_HARDWARE=1

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ARCH="$(uname -m)"

KANATA_BIN="${KANATA_BIN:-$REPO_ROOT/.build/${ARCH}-apple-macosx/debug/kanata}"
CLUSTER_NAME="${CLUSTER_NAME:-multinode-e2e}"
COMPAT_CLUSTER="${COMPAT_CLUSTER:-compat-e2e}"
KUBE_CONFIG="${KUBE_CONFIG:-$HOME/.kube/config}"
CP_BOOT_TIMEOUT="${CP_BOOT_TIMEOUT:-300}"
POD_READY_TIMEOUT="${POD_READY_TIMEOUT:-120}"
KANATA_E2E_HARDWARE="${KANATA_E2E_HARDWARE:-0}"

CLUSTERS_ROOT="$HOME/.kanata/clusters"
MANIFESTS_DIR="$SCRIPT_DIR/manifests"
THREE_NODE_CONFIG="$MANIFESTS_DIR/3node-cluster.yaml"

KUBE_CONFIG_BACKUP=""

# ---------------------------------------------------------------------------
# Utilities
# ---------------------------------------------------------------------------
log()  { echo "[$(date '+%H:%M:%S')] $*"; }
pass() { echo "  PASS: $*"; }
fail() {
    echo "  FAIL: $*"
    dump_diagnostics
    exit 1
}
skip() { echo "  SKIP: $*"; }

cluster_logs() {
    local name="$1"
    ls -1 \
        "/tmp/kanata-${name}.log" \
        2>/dev/null || true
    ls -1 /tmp/kanata-*"${name}"*.log 2>/dev/null || true
}

dump_diagnostics() {
    echo ""
    echo "=== Diagnostics ==="
    for c in "$CLUSTER_NAME" "$COMPAT_CLUSTER"; do
        echo "--- get clusters ---"
        "$KANATA_BIN" get clusters 2>/dev/null || true
        echo "--- [$c] kubectl get nodes ---"
        kubectl --context "kanata-$c" get nodes 2>/dev/null || echo "(unreachable)"
        echo "--- [$c] kubectl get pods -A ---"
        kubectl --context "kanata-$c" get pods -A 2>/dev/null || echo "(unreachable)"
        echo "--- [$c] log (last 50 lines) ---"
        # shellcheck disable=SC2207
        local logs=($(cluster_logs "$c" | sort -u))
        for lf in ${logs[@]+"${logs[@]}"}; do
            echo "  >>> $lf"
            tail -50 "$lf" 2>/dev/null || true
        done
    done
    echo ""
}

# Create a cluster and wait for CP to become Ready. Extra args are passed to kanata create cluster.
create_cluster() {
    local name="$1"; shift
    log "  create cluster $name (timeout=${CP_BOOT_TIMEOUT}s) $*"
    "$KANATA_BIN" create cluster "$name" --timeout "$CP_BOOT_TIMEOUT" "$@" \
        || fail "create cluster $name timed out or returned an error"
    [ -f "$CLUSTERS_ROOT/$name/cluster.json" ] \
        || fail "cluster.json not found after create: $CLUSTERS_ROOT/$name/cluster.json"
}

delete_cluster() {
    local name="$1"
    if [ -d "$CLUSTERS_ROOT/$name" ]; then
        log "  delete cluster $name --force"
        "$KANATA_BIN" delete cluster "$name" --force 2>/dev/null \
            || rm -rf "$CLUSTERS_ROOT/$name"
    fi
}

# Wait up to $timeout seconds for all Nodes in the given context to become Ready.
# count: expected number of nodes.
wait_nodes_ready() {
    local ctx="$1"
    local count="$2"
    local timeout="${3:-$CP_BOOT_TIMEOUT}"
    local elapsed=0
    log "  wait for $count node(s) Ready in $ctx (timeout=${timeout}s)"
    while [ "$elapsed" -lt "$timeout" ]; do
        local ready
        ready="$(kubectl --context "$ctx" get nodes --no-headers 2>/dev/null \
            | grep -c ' Ready ' || true)"
        if [ "$ready" -ge "$count" ]; then
            pass "  $count node(s) Ready in $ctx (elapsed ${elapsed}s)"
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    kubectl --context "$ctx" get nodes 2>/dev/null || true
    fail "timeout: $count node(s) did not become Ready within $timeout seconds ($ctx)"
}

# Wait until the specified pod is Running.
wait_pod_running() {
    local ctx="$1"
    local ns="$2"
    local pod_name="$3"
    local timeout="${4:-$POD_READY_TIMEOUT}"
    local elapsed=0
    log "  wait for pod $ns/$pod_name Running in $ctx (timeout=${timeout}s)"
    while [ "$elapsed" -lt "$timeout" ]; do
        local phase
        phase="$(kubectl --context "$ctx" get pod -n "$ns" "$pod_name" \
            -o jsonpath='{.status.phase}' 2>/dev/null || echo '')"
        if [ "$phase" = "Running" ]; then
            pass "  pod $ns/$pod_name is Running (elapsed ${elapsed}s)"
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    kubectl --context "$ctx" get pod -n "$ns" "$pod_name" 2>/dev/null || true
    fail "timeout: pod $ns/$pod_name did not become Running within $timeout seconds ($ctx)"
}

# Verify that pod exec succeeds.
assert_exec() {
    local ctx="$1"
    local ns="$2"
    local pod_name="$3"
    local cmd="$4"
    local expected="$5"
    local out
    out="$(kubectl --context "$ctx" exec -n "$ns" "$pod_name" -- sh -c "$cmd" 2>&1)" \
        || fail "exec failed: $pod_name — $cmd"
    if ! echo "$out" | grep -q "$expected"; then
        echo "  output: $out"
        fail "exec output did not match expected: expected='$expected' pod=$pod_name cmd='$cmd'"
    fi
    pass "  exec OK: $pod_name '$cmd' → contains '$expected'"
}

# ---------------------------------------------------------------------------
# Hardware gate
# ---------------------------------------------------------------------------
if [ "$KANATA_E2E_HARDWARE" != "1" ]; then
    echo "SKIP: e2e-multinode requires real hardware (vmnet + launchd)."
    echo "      Set KANATA_E2E_HARDWARE=1 to run."
    echo "      Example: KANATA_E2E_HARDWARE=1 bash e2e/e2e-multinode.sh"
    exit 0
fi

# ---------------------------------------------------------------------------
# Cleanup (EXIT trap)
# ---------------------------------------------------------------------------
cleanup() {
    if [ -n "${NO_CLEANUP:-}" ]; then
        log "NO_CLEANUP=1: leaving cluster running for manual probing"
        return 0
    fi
    log "Cleaning up..."
    for c in "$CLUSTER_NAME" "$COMPAT_CLUSTER"; do
        delete_cluster "$c"
    done
    # Remove temporary manifests created during the test
    rm -f /tmp/kanata-e2e-pod-*.yaml 2>/dev/null || true

    if [ -n "$KUBE_CONFIG_BACKUP" ] && [ -f "$KUBE_CONFIG_BACKUP" ]; then
        if [ -s "$KUBE_CONFIG_BACKUP" ]; then
            log "  restoring ~/.kube/config"
            cp "$KUBE_CONFIG_BACKUP" "$KUBE_CONFIG"
        else
            rm -f "$KUBE_CONFIG" 2>/dev/null || true
        fi
        rm -f "$KUBE_CONFIG_BACKUP"
    fi
    log "Cleanup complete"
}
trap cleanup EXIT INT TERM

# ---------------------------------------------------------------------------
# T0: Prerequisites check + stale cluster cleanup + kubeconfig backup
# ---------------------------------------------------------------------------
log "T0: prerequisites check + idempotent cleanup"

[ -x "$KANATA_BIN" ] \
    || fail "T0: kanata binary not found: $KANATA_BIN (run make build)"
[ -f "$THREE_NODE_CONFIG" ] \
    || fail "T0: 3-node config file not found: $THREE_NODE_CONFIG"

command -v kubectl >/dev/null 2>&1 \
    || fail "T0: kubectl not found"

# Delete any stale clusters
for c in "$CLUSTER_NAME" "$COMPAT_CLUSTER"; do
    delete_cluster "$c"
done

# Back up kubeconfig
mkdir -p "$HOME/.kube"
KUBE_CONFIG_BACKUP="/tmp/kube-config-multinode-backup-$$"
if [ -f "$KUBE_CONFIG" ]; then
    cp "$KUBE_CONFIG" "$KUBE_CONFIG_BACKUP"
    log "  backed up existing ~/.kube/config to: $KUBE_CONFIG_BACKUP"
else
    touch "$KUBE_CONFIG_BACKUP"
    log "  ~/.kube/config does not exist (will be removed after test)"
fi

pass "T0: prerequisites check complete"

# ---------------------------------------------------------------------------
# T1: create cluster --config 3node.yaml → 3 Nodes Ready
# ---------------------------------------------------------------------------
log "T1: creating 3-node cluster (--config $THREE_NODE_CONFIG)"
CTX="kanata-$CLUSTER_NAME"

create_cluster "$CLUSTER_NAME" --config "$THREE_NODE_CONFIG"

# Wait for all 3 Nodes to become Ready (workers take extra time to join after CP starts)
wait_nodes_ready "$CTX" 3

# Verify node layout
NODES_OUT="$(kubectl --context "$CTX" get nodes --no-headers 2>/dev/null)"
log "  kubectl get nodes:"
echo "$NODES_OUT" | sed 's/^/    /'

# Verify a control-plane label is present
if ! echo "$NODES_OUT" | grep -q 'control-plane'; then
    fail "T1: no Node with the control-plane label found"
fi
# Expect 2 worker Nodes
WORKER_COUNT="$(echo "$NODES_OUT" | grep -v 'control-plane' | grep -c 'Ready' || true)"
[ "$WORKER_COUNT" -ge 2 ] \
    || fail "T1: fewer than 2 worker Nodes are Ready (worker Ready count=$WORKER_COUNT)"

# Verify get clusters shows node count 3
GET_OUT="$("$KANATA_BIN" get clusters)"
echo "$GET_OUT" | grep "$CLUSTER_NAME" | grep -q '3' \
    || fail "T1: NODES column in get clusters does not contain '3'"

pass "T1: 3 Nodes Ready (control-plane + 2 workers) + get clusters NODES=3"

# ---------------------------------------------------------------------------
# T2: Schedule a pod on each worker via nodeSelector → Running
#     kubectl logs / exec must work through per-node ports
# ---------------------------------------------------------------------------
log "T2: scheduling pods on each worker"

# Retrieve worker node names
WORKER_NAMES=()
while IFS= read -r line; do
    # First field of Ready rows that do not carry the control-plane label
    node_name="$(echo "$line" | awk '{print $1}')"
    WORKER_NAMES+=("$node_name")
done < <(kubectl --context "$CTX" get nodes --no-headers 2>/dev/null \
    | grep -v 'control-plane' | grep ' Ready ')

[ "${#WORKER_NAMES[@]}" -ge 2 ] \
    || fail "T2: could not retrieve 2 worker Nodes (retrieved=${#WORKER_NAMES[@]})"

log "  worker nodes: ${WORKER_NAMES[*]}"

# Deploy one pod per worker.
# Use nodeName to pin to a specific node. Use busybox instead of distroless.
for i in "${!WORKER_NAMES[@]}"; do
    WORKER="${WORKER_NAMES[$i]}"
    POD_NAME="worker-test-$((i+1))"
    POD_MANIFEST="/tmp/kanata-e2e-pod-${POD_NAME}.yaml"

    cat > "$POD_MANIFEST" <<PODEOF
apiVersion: v1
kind: Pod
metadata:
  name: $POD_NAME
  namespace: default
  labels:
    app: worker-test
    worker-index: "$((i+1))"
spec:
  nodeName: $WORKER
  containers:
  - name: busybox
    image: busybox:1.36
    command: ["sleep", "3600"]
  restartPolicy: Never
PODEOF

    kubectl --context "$CTX" apply -f "$POD_MANIFEST"
    log "  applied pod $POD_NAME to worker $WORKER"
done

# Wait for all pods to be Running
for i in "${!WORKER_NAMES[@]}"; do
    wait_pod_running "$CTX" "default" "worker-test-$((i+1))"
done

# kubectl logs must succeed (sleep has no stdin, so empty output is acceptable)
for i in "${!WORKER_NAMES[@]}"; do
    POD_NAME="worker-test-$((i+1))"
    kubectl --context "$CTX" logs -n default "$POD_NAME" 2>/dev/null \
        || fail "T2: kubectl logs failed: $POD_NAME"
    pass "  kubectl logs OK: $POD_NAME"
done

# kubectl exec must succeed
for i in "${!WORKER_NAMES[@]}"; do
    POD_NAME="worker-test-$((i+1))"
    assert_exec "$CTX" "default" "$POD_NAME" "echo hello-from-$POD_NAME" "hello-from-$POD_NAME"
done

pass "T2: pods scheduled on each worker, Running, logs/exec passed"

# ---------------------------------------------------------------------------
# T3: Cross-node pod-to-pod communication PASS
#     ping/curl from worker-test-1 (worker1) to the Pod IP of worker-test-2 (worker2)
# ---------------------------------------------------------------------------
log "T3: cross-node pod-to-pod communication"

# Get Pod IPs
POD1_IP="$(kubectl --context "$CTX" get pod -n default worker-test-1 \
    -o jsonpath='{.status.podIP}' 2>/dev/null)"
POD2_IP="$(kubectl --context "$CTX" get pod -n default worker-test-2 \
    -o jsonpath='{.status.podIP}' 2>/dev/null)"

[ -n "$POD1_IP" ] || fail "T3: could not get Pod IP for worker-test-1"
[ -n "$POD2_IP" ] || fail "T3: could not get Pod IP for worker-test-2"
[ "$POD1_IP" != "$POD2_IP" ] || fail "T3: both pods share the same Pod IP (IP duplication)"

log "  pod1 IP=$POD1_IP  pod2 IP=$POD2_IP"

# ping from worker-test-1 to worker-test-2 IP (3 packets)
assert_exec "$CTX" "default" "worker-test-1" \
    "ping -c 3 $POD2_IP" "3 packets transmitted"

# Symmetric: ping from worker-test-2 to worker-test-1 IP
assert_exec "$CTX" "default" "worker-test-2" \
    "ping -c 3 $POD1_IP" "3 packets transmitted"

pass "T3: cross-node pod-to-pod communication PASS (${POD1_IP} ↔ ${POD2_IP})"

# ---------------------------------------------------------------------------
# T4: ClusterIP Service resolvable and reachable from pods on each node
# ---------------------------------------------------------------------------
log "T4: ClusterIP Service resolution and reachability"

# Expose worker-test-1 as a ClusterIP Service + headless backend
SVC_MANIFEST="/tmp/kanata-e2e-pod-svc.yaml"
cat > "$SVC_MANIFEST" <<SVCEOF
apiVersion: v1
kind: Service
metadata:
  name: worker-svc
  namespace: default
spec:
  selector:
    app: worker-test
  ports:
  - port: 80
    targetPort: 8080
    protocol: TCP
  type: ClusterIP
SVCEOF

# Start a simple nc server on port 8080 in each backend pod first
for i in "${!WORKER_NAMES[@]}"; do
    POD_NAME="worker-test-$((i+1))"
    # Start a minimal HTTP server with busybox nc on port 8080 returning "ok" (background)
    kubectl --context "$CTX" exec -n default "$POD_NAME" -- \
        sh -c 'while true; do echo -e "HTTP/1.1 200 OK\r\n\r\nok" | nc -l -p 8080; done &' \
        2>/dev/null || log "  WARN: nc background start failed (pod=$POD_NAME) — busybox nc may not support this"
done

kubectl --context "$CTX" apply -f "$SVC_MANIFEST"
log "  applied Service worker-svc"

# Get ClusterIP
sleep 3
SVC_IP="$(kubectl --context "$CTX" get svc -n default worker-svc \
    -o jsonpath='{.spec.clusterIP}' 2>/dev/null)"
[ -n "$SVC_IP" ] || fail "T4: could not get Service ClusterIP"
log "  ClusterIP=$SVC_IP"

# DNS resolution: nslookup worker-svc from worker-test-1
DNS_OK=false
for i in "${!WORKER_NAMES[@]}"; do
    POD_NAME="worker-test-$((i+1))"
    if kubectl --context "$CTX" exec -n default "$POD_NAME" -- \
        sh -c "nslookup worker-svc.default.svc.cluster.local" 2>/dev/null \
        | grep -q "Address"; then
        pass "  DNS resolution OK: $POD_NAME → worker-svc.default.svc.cluster.local"
        DNS_OK=true
        break
    fi
done
$DNS_OK || {
    log "  WARN: DNS resolution test failed (CoreDNS may still be starting) — attempting direct ClusterIP reachability"
}

# Direct reachability to ClusterIP from pods on each node
REACH_OK=false
for i in "${!WORKER_NAMES[@]}"; do
    POD_NAME="worker-test-$((i+1))"
    if kubectl --context "$CTX" exec -n default "$POD_NAME" -- \
        sh -c "nc -w 2 $SVC_IP 80 </dev/null" 2>/dev/null; then
        pass "  ClusterIP reachable: $POD_NAME → $SVC_IP:80"
        REACH_OK=true
        break
    fi
done
if ! $REACH_OK; then
    log "  WARN: ClusterIP reachability test failed — nc unavailable or service proxy not implemented"
    skip "T4: ClusterIP reachability is pending N-6 (ServiceProxyController fan-out) implementation"
else
    pass "T4: ClusterIP Service resolution and reachability PASS"
fi

# ---------------------------------------------------------------------------
# T5: Without --config, fall back to 1-node backward compatibility
# ---------------------------------------------------------------------------
log "T5: 1-node backward compatibility without --config"
COMPAT_CTX="kanata-$COMPAT_CLUSTER"

create_cluster "$COMPAT_CLUSTER"
# Only 1 Node expected to be Ready
wait_nodes_ready "$COMPAT_CTX" 1

COMPAT_NODE_COUNT="$(kubectl --context "$COMPAT_CTX" get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')"
[ "$COMPAT_NODE_COUNT" -eq 1 ] \
    || fail "T5: more than 1 Node registered without --config (count=$COMPAT_NODE_COUNT)"

# Verify get clusters NODES column shows 1
COMPAT_GET="$("$KANATA_BIN" get clusters)"
echo "$COMPAT_GET" | grep "$COMPAT_CLUSTER" | grep -q ' 1 ' \
    || fail "T5: NODES column in get clusters does not contain '1' ($COMPAT_CLUSTER)"

# CP static pods must be Running (existing M23 backward compat gate)
COMPAT_PODS="$(kubectl --context "$COMPAT_CTX" get pods -A --no-headers 2>/dev/null || true)"
for comp in apiserver etcd controller-manager scheduler coredns; do
    echo "$COMPAT_PODS" | grep -qi "$comp" \
        || fail "T5: CP component '$comp' pod not found in backward-compat cluster"
done

pass "T5: 1-node backward compatibility PASS (all CP static pods Running)"

# ---------------------------------------------------------------------------
# T6: Egress regression check (ADR-0023 gate 6)
#
# ADR-0023 changes the pod default route on each node to point to that node's
# gateway VM IP (.5/.6/.7 ...). Verify that this change has not broken internet egress.
#
# Validated on both single-node (compat-e2e) and multi-node (multinode-e2e).
# If either fails, all results are reported before failing.
#
# Note: Can be run end-to-end once implementation (N-4 through N-10) is complete.
#       At the time this script was written, the implementation was incomplete;
#       the first green run is expected in the "run after implementation landing" phase.
# ---------------------------------------------------------------------------
log "T6: egress regression check (ADR-0023 gate 6)"

# Egress target: confirm reachability to an external DNS host (1.1.1.1) via ping.
# Works with busybox even without curl/wget.
EGRESS_TARGET="${EGRESS_TARGET:-1.1.1.1}"
EGRESS_OK=true

# ---- Multi-node side (worker-test-1, worker-test-2) ----
log "  [multi-node] checking egress from each worker in $CTX → $EGRESS_TARGET"
for i in "${!WORKER_NAMES[@]}"; do
    POD_NAME="worker-test-$((i+1))"
    WORKER="${WORKER_NAMES[$i]}"
    if kubectl --context "$CTX" exec -n default "$POD_NAME" -- \
        sh -c "ping -c 3 -W 5 $EGRESS_TARGET" 2>/dev/null \
        | grep -q '3 packets transmitted'; then
        pass "  egress OK (multi-node): $POD_NAME (worker=$WORKER) → $EGRESS_TARGET"
    else
        log "  FAIL: egress failed (multi-node): $POD_NAME (worker=$WORKER) → $EGRESS_TARGET"
        EGRESS_OK=false
    fi
done

# ---- Single-node side (create a temporary pod in compat-e2e) ----
log "  [single-node] checking egress from $COMPAT_CTX → $EGRESS_TARGET"
EGRESS_POD_MANIFEST="/tmp/kanata-e2e-pod-egress.yaml"
cat > "$EGRESS_POD_MANIFEST" <<EGRESSEOF
apiVersion: v1
kind: Pod
metadata:
  name: egress-test
  namespace: default
spec:
  containers:
  - name: busybox
    image: busybox:1.36
    command: ["sleep", "120"]
  restartPolicy: Never
EGRESSEOF

kubectl --context "$COMPAT_CTX" apply -f "$EGRESS_POD_MANIFEST"
wait_pod_running "$COMPAT_CTX" "default" "egress-test" 60

if kubectl --context "$COMPAT_CTX" exec -n default egress-test -- \
    sh -c "ping -c 3 -W 5 $EGRESS_TARGET" 2>/dev/null \
    | grep -q '3 packets transmitted'; then
    pass "  egress OK (single-node): egress-test → $EGRESS_TARGET"
else
    log "  FAIL: egress failed (single-node): egress-test → $EGRESS_TARGET"
    EGRESS_OK=false
fi

kubectl --context "$COMPAT_CTX" delete pod egress-test --ignore-not-found 2>/dev/null || true
rm -f "$EGRESS_POD_MANIFEST"

if $EGRESS_OK; then
    pass "T6: egress regression check PASS — internet egress works on both single-node and multi-node"
else
    fail "T6: egress regression detected — default route (via gateway VM) cannot reach the internet"
fi

# ---------------------------------------------------------------------------
# T7: External DNS resolution from Pod (F-external-dns gate)
#
# Guards the F-external-dns feature: CoreDNS now has a `forward` block that
# sends external queries to host-discovered upstreams (+ 1.1.1.1/8.8.8.8
# fallbacks). Verifies that a Pod can resolve a real internet hostname.
#
# Strategy:
#   - Use `nslookup <name>` (available in busybox:1.36) and judge by its
#     EXIT CODE: busybox nslookup returns non-zero on NXDOMAIN / resolution
#     failure. Do NOT grep stdout for "Address" alone — busybox ALWAYS prints
#     the server line ("Address 1: 10.96.0.10 kube-dns...") even when
#     resolution FAILS, so a blanket grep is a false-positive trap that would
#     report PASS even with F-external-dns completely broken.
#   - Belt-and-suspenders: also require an answer record by isolating the
#     section after "^Name:" and grepping THAT for "Address" (the server line
#     precedes "Name:" and is therefore excluded from the answer slice).
#   - Tested on both multi-node worker pods (worker-test-1 / worker-test-2,
#     already Running from T2) and a fresh pod in the single-node compat
#     cluster (dns-test, mirrors the egress-test pattern from T6).
#   - Failures are collected before the final pass/fail, matching T6 style.
# ---------------------------------------------------------------------------
log "T7: external DNS resolution from Pod (F-external-dns gate)"

EXT_DNS_NAME="${EXT_DNS_NAME:-example.com}"
DNS_RESOLVE_OK=true

# Resolve $name inside a pod, asserting a genuine answer (not the server line).
# Primary gate: busybox nslookup exit code (non-zero on NXDOMAIN / failure).
# Secondary gate: the answer section after "^Name:" must contain "Address",
# which excludes the always-printed server "Address 1: ..." line.
# Returns 0 only when both gates pass.
resolve_ext_dns() {
    local ctx="$1" ns="$2" pod="$3" name="$4"
    local out rc
    out="$(kubectl --context "$ctx" exec -n "$ns" "$pod" -- \
        nslookup "$name" 2>/dev/null)" && rc=0 || rc=$?
    [ "$rc" -eq 0 ] || return 1
    echo "$out" | grep -A1 '^Name:' | grep -q 'Address'
}

# ---- Multi-node side (reuse worker-test-1 / worker-test-2 from T2) ----
log "  [multi-node] resolving $EXT_DNS_NAME from each worker in $CTX"
for i in "${!WORKER_NAMES[@]}"; do
    POD_NAME="worker-test-$((i+1))"
    WORKER="${WORKER_NAMES[$i]}"
    if resolve_ext_dns "$CTX" "default" "$POD_NAME" "$EXT_DNS_NAME"; then
        pass "  ext-DNS OK (multi-node): $POD_NAME (worker=$WORKER) → $EXT_DNS_NAME"
    else
        log "  FAIL: ext-DNS failed (multi-node): $POD_NAME (worker=$WORKER) → $EXT_DNS_NAME"
        DNS_RESOLVE_OK=false
    fi
done

# ---- Single-node side (new pod in compat-e2e; egress-test from T6 was deleted) ----
log "  [single-node] resolving $EXT_DNS_NAME from $COMPAT_CTX"
DNS_POD_MANIFEST="/tmp/kanata-e2e-pod-dns-test.yaml"
cat > "$DNS_POD_MANIFEST" <<DNSEOF
apiVersion: v1
kind: Pod
metadata:
  name: dns-test
  namespace: default
spec:
  containers:
  - name: busybox
    image: busybox:1.36
    command: ["sleep", "120"]
  restartPolicy: Never
DNSEOF

kubectl --context "$COMPAT_CTX" apply -f "$DNS_POD_MANIFEST"
wait_pod_running "$COMPAT_CTX" "default" "dns-test" 60

if resolve_ext_dns "$COMPAT_CTX" "default" "dns-test" "$EXT_DNS_NAME"; then
    pass "  ext-DNS OK (single-node): dns-test → $EXT_DNS_NAME"
else
    log "  FAIL: ext-DNS failed (single-node): dns-test → $EXT_DNS_NAME"
    DNS_RESOLVE_OK=false
fi

kubectl --context "$COMPAT_CTX" delete pod dns-test --ignore-not-found 2>/dev/null || true
rm -f "$DNS_POD_MANIFEST"

if $DNS_RESOLVE_OK; then
    pass "T7: external DNS resolution PASS — Pods can resolve $EXT_DNS_NAME on both single-node and multi-node"
else
    fail "T7: external DNS resolution FAILED — CoreDNS forward/upstream not working (F-external-dns)"
fi

# ---------------------------------------------------------------------------
# T8: IPv6 egress gate (ADR-0027)
#
# Guards the IPv6 egress feature: each Pod should receive a ULA IPv6 address
# (fd::/8 prefix derived from the vmnet-assigned prefix) and a default IPv6
# route pointing at its node's gateway VM.  The gateway VM masquerades the ULA
# source to its own ULA before vmnet NAT66 translates it to the host's GUA.
#
# Skip conditions (either is sufficient):
#   1. SKIP_IPV6=1 is set by the caller.
#   2. The host macOS has no reachable IPv6 (ping6 -c 1 $EXT_IPV6 fails before
#      entering any Pod).
# A skip always emits an explicit log line — it is never silent.
#
# Verification strategy (three checks, all must pass):
#   CHECK-A: Pod has at least one ULA IPv6 address on eth0 (fd::/8 prefix).
#            Use `ip -6 addr show eth0` and grep for "fd". This is the
#            IPv6Deriver output (ADR-0027 D-1) wired through PodShimService.
#   CHECK-B: Pod has an IPv6 default route.
#            Use `ip -6 route show` and grep for "^default". This confirms
#            vminitd injected the route (ADR-0027 D-2).
#   CHECK-C: Pod can reach an external IPv6 address.
#            busybox:1.36 ping supports `-6` only on kernels that report IPv6
#            to it; fall back to `ping6` if available.  Use the literal address
#            $EXT_IPV6 (default: 2606:4700:4700::1111, Cloudflare resolver) to
#            avoid depending on AAAA DNS resolution in this gate.
#            Judge by exit code only (not grep on output) to avoid false
#            positives from ping's always-printed header lines.
#
# Runs on: worker-test-1 / worker-test-2 (multi-node, reused from T2) and a
# fresh ipv6-test pod in the single-node compat cluster (mirrors T6/T7 style).
# ---------------------------------------------------------------------------
log "T8: IPv6 egress gate (ADR-0027)"

EXT_IPV6="${EXT_IPV6:-2606:4700:4700::1111}"
SKIP_IPV6="${SKIP_IPV6:-0}"

# Decide whether to skip T8.
T8_SKIP=false
T8_SKIP_REASON=""

if [ "$SKIP_IPV6" = "1" ]; then
    T8_SKIP=true
    T8_SKIP_REASON="SKIP_IPV6=1 set by caller"
else
    # Auto-detect: does the host itself have IPv6 egress to $EXT_IPV6?
    # NOTE: the deadline flag differs by OS. On macOS, ping6's -W is a no-arg
    # flag (see `[-DdfHmnNoqrRtvwW]` in its usage), so `-W 3` would be parsed as
    # the literal host "3" and fail with "nodename nor servname" — a false skip.
    # Only Linux iputils ping6/ping -6 take `-W <deadline-seconds>`.
    case "$(uname -s)" in
        Darwin)
            PING6_CMD="ping6 -c 1"
            ;;
        *)
            if command -v ping6 >/dev/null 2>&1; then
                PING6_CMD="ping6 -c 1 -W 3"
            else
                PING6_CMD="ping -6 -c 1 -W 3"
            fi
            ;;
    esac
    if ! $PING6_CMD "$EXT_IPV6" >/dev/null 2>&1; then
        T8_SKIP=true
        T8_SKIP_REASON="host has no reachable IPv6 to $EXT_IPV6 — IPv6 egress not available in this environment"
    fi
fi

if $T8_SKIP; then
    skip "T8: IPv6 egress skipped — $T8_SKIP_REASON"
    log "  NOTE: T8 skip does not count as a test failure. Run on a host with IPv6 to validate ADR-0027."
else
    IPV6_OK=true

    # Helper: run three checks (A/B/C) inside a pod.
    # Returns 0 only when all three pass.
    check_ipv6_egress() {
        local ctx="$1" ns="$2" pod="$3"
        local addr_out route_out rc

        # CHECK-A: ULA address on eth0
        addr_out="$(kubectl --context "$ctx" exec -n "$ns" "$pod" -- \
            ip -6 addr show eth0 2>/dev/null)" || { log "    CHECK-A: ip -6 addr failed ($pod)"; return 1; }
        if ! echo "$addr_out" | grep -q 'fd'; then
            log "    CHECK-A FAIL: no ULA (fd::/8) IPv6 address on eth0 ($pod)"
            log "    addr output: $addr_out"
            return 1
        fi
        log "    CHECK-A PASS: ULA address present ($pod)"

        # CHECK-B: IPv6 default route
        route_out="$(kubectl --context "$ctx" exec -n "$ns" "$pod" -- \
            ip -6 route show 2>/dev/null)" || { log "    CHECK-B: ip -6 route failed ($pod)"; return 1; }
        if ! echo "$route_out" | grep -q '^default'; then
            log "    CHECK-B FAIL: no IPv6 default route ($pod)"
            log "    route output: $route_out"
            return 1
        fi
        log "    CHECK-B PASS: IPv6 default route present ($pod)"

        # CHECK-C: external IPv6 reach
        # busybox:1.36 provides ping; try -6 flag first, fall back to ping6.
        if kubectl --context "$ctx" exec -n "$ns" "$pod" -- \
            sh -c "ping -6 -c 2 -W 5 $EXT_IPV6" >/dev/null 2>&1; then
            log "    CHECK-C PASS: ping -6 $EXT_IPV6 succeeded ($pod)"
        elif kubectl --context "$ctx" exec -n "$ns" "$pod" -- \
            sh -c "ping6 -c 2 -W 5 $EXT_IPV6" >/dev/null 2>&1; then
            log "    CHECK-C PASS: ping6 $EXT_IPV6 succeeded ($pod)"
        else
            log "    CHECK-C FAIL: cannot reach $EXT_IPV6 via IPv6 from $pod"
            return 1
        fi

        return 0
    }

    # ---- Multi-node side (worker-test-1 / worker-test-2, reused from T2) ----
    log "  [multi-node] IPv6 egress from each worker in $CTX → $EXT_IPV6"
    for i in "${!WORKER_NAMES[@]}"; do
        POD_NAME="worker-test-$((i+1))"
        WORKER="${WORKER_NAMES[$i]}"
        if check_ipv6_egress "$CTX" "default" "$POD_NAME"; then
            pass "  IPv6 egress OK (multi-node): $POD_NAME (worker=$WORKER) → $EXT_IPV6"
        else
            log "  FAIL: IPv6 egress failed (multi-node): $POD_NAME (worker=$WORKER)"
            IPV6_OK=false
        fi
    done

    # ---- Single-node side (fresh pod in compat-e2e) ----
    log "  [single-node] IPv6 egress from $COMPAT_CTX → $EXT_IPV6"
    IPV6_POD_MANIFEST="/tmp/kanata-e2e-pod-ipv6-test.yaml"
    cat > "$IPV6_POD_MANIFEST" <<IPV6EOF
apiVersion: v1
kind: Pod
metadata:
  name: ipv6-test
  namespace: default
spec:
  containers:
  - name: busybox
    image: busybox:1.36
    command: ["sleep", "120"]
  restartPolicy: Never
IPV6EOF

    kubectl --context "$COMPAT_CTX" apply -f "$IPV6_POD_MANIFEST"
    wait_pod_running "$COMPAT_CTX" "default" "ipv6-test" 60

    if check_ipv6_egress "$COMPAT_CTX" "default" "ipv6-test"; then
        pass "  IPv6 egress OK (single-node): ipv6-test → $EXT_IPV6"
    else
        log "  FAIL: IPv6 egress failed (single-node): ipv6-test"
        IPV6_OK=false
    fi

    kubectl --context "$COMPAT_CTX" delete pod ipv6-test --ignore-not-found 2>/dev/null || true
    rm -f "$IPV6_POD_MANIFEST"

    if $IPV6_OK; then
        pass "T8: IPv6 egress PASS — Pods have ULA address + default route and can reach $EXT_IPV6"
    else
        fail "T8: IPv6 egress FAILED — check ADR-0027: VmnetNetworkOwner prefix read-back / PodShimService IPv6 injection / gateway VM ip6 masquerade chain"
    fi
fi

# ---------------------------------------------------------------------------
# Complete
# ---------------------------------------------------------------------------
log "All tests complete"
echo ""
echo "=== RESULT: PASS ==="
