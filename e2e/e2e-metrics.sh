#!/usr/bin/env bash
# e2e-metrics.sh — metrics-server + namespace-deletion acceptance test
#
# Guards the fix that adds a static route inside the kube-apiserver microVM so
# it can reach Service ClusterIPs (via the gateway VM).  Before the fix the
# metrics-server aggregated APIService (v1beta1.metrics.k8s.io) was always
# Available=False (FailedDiscoveryCheck) because the apiserver could not open a
# TCP connection to the metrics-server ClusterIP — blocking both `kubectl top`
# AND namespace deletion (the namespace controller's discovery step fails on any
# unavailable aggregated API, leaving namespaces stuck Terminating forever).
#
# Test gates:
#   T0: Prerequisites check + stale cluster cleanup + kubeconfig backup + cluster create
#   T1: metrics APIService Available=True
#         Poll v1beta1.metrics.k8s.io until Available=True (bounded timeout).
#         FAIL if it never becomes Available — this is the direct indicator of the
#         kube-apiserver → metrics-server ClusterIP reachability fix.
#   T2: kubectl top nodes
#         Poll `kubectl top nodes` until it returns at least one node row with a
#         CPU/memory value (not an error).  Metrics-server needs one scrape
#         interval (~60 s) after becoming Available before data is ready.
#   T3: kubectl top pods
#         Poll `kubectl top pods -A` until it returns at least one pod row.
#         Bounded retry matching T2.
#   T4: namespace deletion completes — not stuck Terminating
#         Create throwaway namespace e2e-nsdel, put a ConfigMap in it, issue
#         `kubectl delete namespace e2e-nsdel`, then wait until the namespace is
#         completely gone.  FAIL if it is still present (Terminating or otherwise)
#         after the timeout.  This is the regression gate for the namespace-
#         controller discovery bug that depended on the same fix as T1.
#   Tn: Cleanup (EXIT trap)
#
# Node pinning (per e2e-pod-pin.md):
#   Any user Pod created in this test uses
#     nodeSelector: type: virtual-kubelet
#     tolerations: virtual-kubelet.io/provider
#   to prevent kind (if present in the environment) from falsely accepting pods.
#
# Prerequisites:
#   - make build completed (or specify binary via KANATA_BIN).
#   - kanata binary must be entitlement-signed: vm.entitlements
#     codesign --force --sign - --entitlements signing/vm.entitlements \
#         .build/<arch>-apple-macosx/debug/kanata
#   - create cluster must not be run as root; sudo is not required.
#   - metrics-server must be deployed as a static pod / addon by kanata
#     (it is included in the control-plane bundle as of the fix being tested).
#
# Environment variables:
#   KANATA_BIN              kanata binary (default: .build/<arch>/debug/kanata)
#   CLUSTER_NAME            test cluster name (default: metrics-e2e)
#   KUBE_CONFIG             kubeconfig merge target (default: ~/.kube/config)
#   CP_BOOT_TIMEOUT         seconds for create cluster --timeout (default: 300)
#   METRICS_API_TIMEOUT     seconds to wait for APIService Available (default: 180)
#   TOP_TIMEOUT             seconds to wait for top nodes/pods to return data (default: 180)
#   NS_DELETE_TIMEOUT       seconds to wait for namespace to disappear (default: 120)
#   KANATA_E2E_HARDWARE     set to 1 to run; unset/0 skips with exit 0
#
# Usage example:
#   make build && \
#   codesign --force --sign - --entitlements signing/vm.entitlements \
#       .build/$(uname -m)-apple-macosx/debug/kanata && \
#   KANATA_E2E_HARDWARE=1 bash e2e/e2e-metrics.sh
#
# Makefile target:
#   make e2e-metrics   — requires build + runs with KANATA_E2E_HARDWARE=1

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ARCH="$(uname -m)"

KANATA_BIN="${KANATA_BIN:-$REPO_ROOT/.build/${ARCH}-apple-macosx/debug/kanata}"
CLUSTER_NAME="${CLUSTER_NAME:-metrics-e2e}"
KUBE_CONFIG="${KUBE_CONFIG:-$HOME/.kube/config}"
CP_BOOT_TIMEOUT="${CP_BOOT_TIMEOUT:-300}"
METRICS_API_TIMEOUT="${METRICS_API_TIMEOUT:-180}"
TOP_TIMEOUT="${TOP_TIMEOUT:-180}"
NS_DELETE_TIMEOUT="${NS_DELETE_TIMEOUT:-120}"
KANATA_E2E_HARDWARE="${KANATA_E2E_HARDWARE:-0}"

CLUSTERS_ROOT="$HOME/.kanata/clusters"
KUBE_CONFIG_BACKUP=""

# ---------------------------------------------------------------------------
# Utilities (matching conventions from e2e-multinode.sh / e2e-storage.sh)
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
    ls -1 "/tmp/kanata-${name}.log" 2>/dev/null || true
    ls -1 /tmp/kanata-*"${name}"*.log 2>/dev/null || true
}

dump_diagnostics() {
    echo ""
    echo "=== Diagnostics ==="
    echo "--- get clusters ---"
    "$KANATA_BIN" get clusters 2>/dev/null || true
    echo "--- kubectl get nodes ---"
    kubectl --context "$CTX" get nodes 2>/dev/null || echo "(unreachable)"
    echo "--- kubectl get pods -A ---"
    kubectl --context "$CTX" get pods -A 2>/dev/null || echo "(unreachable)"
    echo "--- kubectl get apiservice v1beta1.metrics.k8s.io ---"
    kubectl --context "$CTX" get apiservice v1beta1.metrics.k8s.io -o yaml 2>/dev/null || echo "(not found)"
    echo "--- metrics-server pod logs (last 50 lines) ---"
    MS_POD="$(kubectl --context "$CTX" get pod -n kube-system \
        -l k8s-app=metrics-server \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo '')"
    if [ -n "$MS_POD" ]; then
        kubectl --context "$CTX" logs -n kube-system "$MS_POD" --tail=50 2>/dev/null || true
    else
        echo "(metrics-server pod not found)"
    fi
    echo "--- log files (last 80 lines) ---"
    # shellcheck disable=SC2207
    local logs=($(cluster_logs "$CLUSTER_NAME" | sort -u))
    for lf in ${logs[@]+"${logs[@]}"}; do
        echo "  >>> $lf"
        tail -80 "$lf" 2>/dev/null || true
    done
    echo ""
}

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
            pass "$count node(s) Ready in $ctx (elapsed ${elapsed}s)"
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    kubectl --context "$ctx" get nodes 2>/dev/null || true
    fail "timeout: $count node(s) did not become Ready within $timeout seconds ($ctx)"
}

# ---------------------------------------------------------------------------
# Hardware gate
# ---------------------------------------------------------------------------
if [ "$KANATA_E2E_HARDWARE" != "1" ]; then
    echo "SKIP: e2e-metrics requires real hardware (vmnet + launchd)."
    echo "      Set KANATA_E2E_HARDWARE=1 to run."
    echo "      Example: KANATA_E2E_HARDWARE=1 bash e2e/e2e-metrics.sh"
    exit 0
fi

# CTX must be set before dump_diagnostics can work; pre-declare it here so the
# EXIT trap (below) does not reference an unset variable under set -u.
CTX="kanata-$CLUSTER_NAME"

# ---------------------------------------------------------------------------
# Cleanup (EXIT trap)
# ---------------------------------------------------------------------------
cleanup() {
    if [ -n "${NO_CLEANUP:-}" ]; then
        log "NO_CLEANUP=1: leaving cluster running for manual probing"
        return 0
    fi
    log "Cleaning up..."
    # Remove the throwaway namespace if it still exists (idempotent)
    kubectl --context "$CTX" delete namespace e2e-nsdel --ignore-not-found \
        --timeout=30s 2>/dev/null || true
    delete_cluster "$CLUSTER_NAME"
    rm -f /tmp/kanata-e2e-metrics-*.yaml 2>/dev/null || true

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
# T0: Prerequisites check + stale cluster cleanup + kubeconfig backup + cluster create
# ---------------------------------------------------------------------------
log "T0: prerequisites check + idempotent cleanup + cluster create"

[ -x "$KANATA_BIN" ] \
    || fail "T0: kanata binary not found: $KANATA_BIN (run make build)"

command -v kubectl >/dev/null 2>&1 \
    || fail "T0: kubectl not found"

# Delete any stale cluster from a previous interrupted run
delete_cluster "$CLUSTER_NAME"

# Back up kubeconfig
mkdir -p "$HOME/.kube"
KUBE_CONFIG_BACKUP="/tmp/kube-config-metrics-backup-$$"
if [ -f "$KUBE_CONFIG" ]; then
    cp "$KUBE_CONFIG" "$KUBE_CONFIG_BACKUP"
    log "  backed up existing ~/.kube/config to: $KUBE_CONFIG_BACKUP"
else
    touch "$KUBE_CONFIG_BACKUP"
    log "  ~/.kube/config does not exist (will be removed after test)"
fi

# Create single-node cluster (no --config → 1-node default, backward compat)
create_cluster "$CLUSTER_NAME"

# Wait for the single node to become Ready
wait_nodes_ready "$CTX" 1

pass "T0: prerequisites check, cleanup, cluster create complete"

# ---------------------------------------------------------------------------
# T1: metrics APIService Available=True
#
# The kube-apiserver → metrics-server ClusterIP reachability fix is the root
# cause.  We poll the APIService's Available condition until it flips to True.
# Before the fix this condition permanently stayed at False (FailedDiscoveryCheck)
# because the apiserver VM had no route to the Service subnet.
#
# Strategy:
#   - `kubectl get apiservice v1beta1.metrics.k8s.io -o jsonpath=...` extracts
#     the status value of the condition whose type is "Available".
#   - We loop with a 10 s sleep until the value is "True" or we hit the timeout.
#   - On timeout we print the full APIService object for diagnosis and FAIL.
# ---------------------------------------------------------------------------
log "T1: waiting for metrics APIService Available=True (timeout=${METRICS_API_TIMEOUT}s)"

T1_ELAPSED=0
T1_STATUS=""
while [ "$T1_ELAPSED" -lt "$METRICS_API_TIMEOUT" ]; do
    T1_STATUS="$(kubectl --context "$CTX" get apiservice v1beta1.metrics.k8s.io \
        -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' \
        2>/dev/null || echo '')"
    if [ "$T1_STATUS" = "True" ]; then
        pass "T1: v1beta1.metrics.k8s.io Available=True (elapsed ${T1_ELAPSED}s)"
        break
    fi
    log "  T1: v1beta1.metrics.k8s.io Available='${T1_STATUS}' — waiting... (${T1_ELAPSED}s / ${METRICS_API_TIMEOUT}s)"
    sleep 10
    T1_ELAPSED=$((T1_ELAPSED + 10))
done

if [ "$T1_STATUS" != "True" ]; then
    echo "  observed Available status: '${T1_STATUS}'"
    kubectl --context "$CTX" get apiservice v1beta1.metrics.k8s.io -o yaml 2>/dev/null || true
    fail "T1: v1beta1.metrics.k8s.io never became Available=True within ${METRICS_API_TIMEOUT}s — kube-apiserver cannot reach metrics-server ClusterIP (static route to gateway VM missing?)"
fi

# ---------------------------------------------------------------------------
# T2: kubectl top nodes returns at least one node row with CPU/memory data
#
# metrics-server needs one scrape interval (~60 s) after the APIService becomes
# Available before node metrics are populated.  We therefore poll with a bounded
# retry rather than running `kubectl top nodes` once.
#
# Assertion: the output contains at least one line where both CPU (e.g. "123m")
# and memory (e.g. "456Mi") columns are present.  We check for a number followed
# by "m" (millicores) in the CPU column and a number followed by "Mi" or "Ki" in
# the memory column.  This avoids false positives from the header line
# ("NAME   CPU(cores)   MEMORY(bytes)") and error messages.
# ---------------------------------------------------------------------------
log "T2: kubectl top nodes — waiting for node metrics (timeout=${TOP_TIMEOUT}s)"

T2_ELAPSED=0
T2_OUT=""
T2_OK=false
while [ "$T2_ELAPSED" -lt "$TOP_TIMEOUT" ]; do
    T2_OUT="$(kubectl --context "$CTX" top nodes 2>&1 || true)"
    # A valid data row has: NAME <spaces> NNNm <spaces> NNN(Ki|Mi|Gi)
    if echo "$T2_OUT" | grep -qE '^[^ ]+[[:space:]]+[0-9]+m[[:space:]]+[0-9]+(Ki|Mi|Gi)'; then
        T2_OK=true
        break
    fi
    log "  T2: top nodes output not yet ready (${T2_ELAPSED}s / ${TOP_TIMEOUT}s):"
    echo "$T2_OUT" | sed 's/^/    /'
    sleep 10
    T2_ELAPSED=$((T2_ELAPSED + 10))
done

if ! $T2_OK; then
    echo "  last observed output:"
    echo "$T2_OUT" | sed 's/^/    /'
    fail "T2: kubectl top nodes did not return CPU/memory data within ${TOP_TIMEOUT}s — metrics-server not serving node metrics"
fi

log "  kubectl top nodes output:"
echo "$T2_OUT" | sed 's/^/    /'
pass "T2: kubectl top nodes returned node CPU/memory data (elapsed ${T2_ELAPSED}s)"

# ---------------------------------------------------------------------------
# T3: kubectl top pods -A returns at least one pod row with CPU/memory data
#
# Same bounded-retry pattern as T2.  We use -A (all namespaces) to cast the
# widest net; kube-system pods (apiserver, etcd, coredns, metrics-server itself)
# should all produce entries once metrics-server has scraped them.
#
# Assertion: output contains a line with NAMESPACE, NAME, CPU, MEMORY columns
# where the CPU column ends in "m" and the MEMORY column ends in "Ki", "Mi", or
# "Gi".  The header line ("NAMESPACE   NAME   CPU(cores)   MEMORY(bytes)") and
# error messages do not match this pattern.
# ---------------------------------------------------------------------------
log "T3: kubectl top pods -A — waiting for pod metrics (timeout=${TOP_TIMEOUT}s)"

T3_ELAPSED=0
T3_OUT=""
T3_OK=false
while [ "$T3_ELAPSED" -lt "$TOP_TIMEOUT" ]; do
    T3_OUT="$(kubectl --context "$CTX" top pods -A 2>&1 || true)"
    # A valid pod data row: NAMESPACE <sp> NAME <sp> NNNm <sp> NNN(Ki|Mi|Gi)
    if echo "$T3_OUT" | grep -qE '^[^ ]+[[:space:]]+[^ ]+[[:space:]]+[0-9]+m[[:space:]]+[0-9]+(Ki|Mi|Gi)'; then
        T3_OK=true
        break
    fi
    log "  T3: top pods output not yet ready (${T3_ELAPSED}s / ${TOP_TIMEOUT}s):"
    echo "$T3_OUT" | sed 's/^/    /'
    sleep 10
    T3_ELAPSED=$((T3_ELAPSED + 10))
done

if ! $T3_OK; then
    echo "  last observed output:"
    echo "$T3_OUT" | sed 's/^/    /'
    fail "T3: kubectl top pods -A did not return CPU/memory data within ${TOP_TIMEOUT}s — metrics-server not serving pod metrics"
fi

log "  kubectl top pods -A output (first 10 lines):"
echo "$T3_OUT" | head -10 | sed 's/^/    /'
pass "T3: kubectl top pods -A returned pod CPU/memory data (elapsed ${T3_ELAPSED}s)"

# ---------------------------------------------------------------------------
# T4: namespace deletion completes — namespace must not get stuck Terminating
#
# Before the fix, the namespace controller's discovery step failed on the
# unavailable aggregated API (v1beta1.metrics.k8s.io Available=False), causing
# every namespace deletion to hang in Terminating forever.
#
# Procedure:
#   1. Create namespace e2e-nsdel.
#   2. Create a ConfigMap in it (gives the namespace controller actual work).
#   3. Issue `kubectl delete namespace e2e-nsdel`.
#   4. Poll until the namespace is completely gone (not present in `get ns`).
#      FAIL if it is still present (Terminating or otherwise) after NS_DELETE_TIMEOUT.
#
# We do NOT use `kubectl delete namespace --wait=true --timeout=Xs` because:
#   a) the --wait flag's timeout is not guaranteed to cause exit 1 on macOS
#      versions of kubectl, and
#   b) we want the explicit loop so failure output is diagnostic.
# ---------------------------------------------------------------------------
log "T4: namespace deletion — e2e-nsdel must not get stuck Terminating (timeout=${NS_DELETE_TIMEOUT}s)"

# Step 1: create throwaway namespace
kubectl --context "$CTX" create namespace e2e-nsdel \
    || fail "T4: could not create namespace e2e-nsdel"
log "  created namespace e2e-nsdel"

# Step 2: put a ConfigMap in it
kubectl --context "$CTX" create configmap e2e-marker \
    --namespace e2e-nsdel \
    --from-literal=key=value \
    || fail "T4: could not create ConfigMap in e2e-nsdel"
log "  created ConfigMap e2e-marker in e2e-nsdel"

# Step 3: issue delete (do not --wait; we poll manually below)
kubectl --context "$CTX" delete namespace e2e-nsdel \
    || fail "T4: kubectl delete namespace e2e-nsdel returned an error"
log "  delete namespace e2e-nsdel issued — polling until gone"

# Step 4: poll until the namespace disappears
T4_ELAPSED=0
T4_GONE=false
while [ "$T4_ELAPSED" -lt "$NS_DELETE_TIMEOUT" ]; do
    NS_STATUS="$(kubectl --context "$CTX" get namespace e2e-nsdel \
        -o jsonpath='{.status.phase}' 2>/dev/null || echo 'NotFound')"
    if [ "$NS_STATUS" = "NotFound" ]; then
        T4_GONE=true
        break
    fi
    log "  T4: namespace e2e-nsdel still present (phase='${NS_STATUS}') — waiting... (${T4_ELAPSED}s / ${NS_DELETE_TIMEOUT}s)"
    sleep 5
    T4_ELAPSED=$((T4_ELAPSED + 5))
done

if ! $T4_GONE; then
    echo "  namespace e2e-nsdel is still present after ${NS_DELETE_TIMEOUT}s:"
    kubectl --context "$CTX" get namespace e2e-nsdel -o yaml 2>/dev/null || true
    fail "T4: namespace e2e-nsdel did not terminate within ${NS_DELETE_TIMEOUT}s — namespace controller discovery likely still failing (aggregated API not Available?)"
fi

pass "T4: namespace e2e-nsdel deleted cleanly — not stuck Terminating (elapsed ${T4_ELAPSED}s)"

# ---------------------------------------------------------------------------
# Complete
# ---------------------------------------------------------------------------
log "All tests complete"
echo ""
echo "=== RESULT: PASS ==="
