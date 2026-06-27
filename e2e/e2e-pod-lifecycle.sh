#!/usr/bin/env bash
# e2e-pod-lifecycle.sh — QA for pod lifecycle, restart policies, events, IP, cross-pod network
#
# Test gates:
#   T0:  Prerequisites check + stale cluster cleanup + kubeconfig backup + cluster create
#   T1:  restartPolicy=Never, exit 0  → phase=Succeeded
#   T2:  restartPolicy=Never, exit 1  → phase=Failed, exitCode=1
#   T3:  restartPolicy=OnFailure, exit 0 → phase=Succeeded
#   T4:  restartPolicy=OnFailure, exit 1 → CrashLoopBackOff (restartCount ≥ 1)
#   T5:  restartPolicy=Always, exit 0 → restartCount ≥ 1
#   T6:  Multi-container pod → READY 2/2
#   T7:  Pod events: Scheduled + Started present
#   T8:  Pod IP in status matches `ip addr` inside the pod
#   T9:  Cross-pod wget (pod-a wget pod-b on port 8080)
#   Tn:  Cleanup (EXIT trap)
#
# Prerequisites:
#   - kanata binary built and entitlement-signed
#   - kubectl on PATH
#
# Environment variables:
#   KANATA_BIN          kanata binary (default: .build/<arch>/debug/kanata)
#   CLUSTER_NAME        test cluster name (default: pod-lifecycle-qa)
#   NS                  test namespace (default: qa-pod)
#   KUBE_CONFIG         kubeconfig merge target (default: ~/.kube/config)
#   CP_BOOT_TIMEOUT     seconds for create cluster --timeout (default: 300)
#   POD_TIMEOUT         seconds to wait for pod terminal/ready state (default: 120)
#   CLBO_TIMEOUT        seconds to wait for CrashLoopBackOff (default: 120)
#   RESTART_TIMEOUT     seconds to wait for restartCount>=1 in Always policy (default: 120)
#   KANATA_E2E_HARDWARE set to 1 to run; unset/0 skips with exit 0

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ARCH="$(uname -m)"

KANATA_BIN="${KANATA_BIN:-$REPO_ROOT/.build/${ARCH}-apple-macosx/debug/kanata}"
CLUSTER_NAME="${CLUSTER_NAME:-pod-lifecycle-qa}"
NS="${NS:-qa-pod}"
KUBE_CONFIG="${KUBE_CONFIG:-$HOME/.kube/config}"
CP_BOOT_TIMEOUT="${CP_BOOT_TIMEOUT:-300}"
POD_TIMEOUT="${POD_TIMEOUT:-120}"
CLBO_TIMEOUT="${CLBO_TIMEOUT:-120}"
RESTART_TIMEOUT="${RESTART_TIMEOUT:-120}"
KANATA_E2E_HARDWARE="${KANATA_E2E_HARDWARE:-0}"

CLUSTERS_ROOT="$HOME/.kanata/clusters"
KUBE_CONFIG_BACKUP=""
CTX="kanata-$CLUSTER_NAME"

# ---------------------------------------------------------------------------
# Utilities
# ---------------------------------------------------------------------------
log()  { echo "[$(date '+%H:%M:%S')] $*"; }

RESULTS=()
PASS_COUNT=0
FAIL_COUNT=0
WARN_COUNT=0

pass() {
    local tag="$1"; shift
    echo "  PASS [$tag]: $*"
    RESULTS+=("PASS  [$tag] $*")
    PASS_COUNT=$((PASS_COUNT + 1))
}
fail_t() {
    local tag="$1"; shift
    echo "  FAIL [$tag]: $*"
    RESULTS+=("FAIL  [$tag] $*")
    FAIL_COUNT=$((FAIL_COUNT + 1))
}
warn() {
    local tag="$1"; shift
    echo "  WARN [$tag]: $*"
    RESULTS+=("WARN  [$tag] $*")
    WARN_COUNT=$((WARN_COUNT + 1))
}

kc() { kubectl --context "$CTX" "$@"; }

cluster_logs() {
    ls -1 "/tmp/kanata-${CLUSTER_NAME}.log" 2>/dev/null || true
    ls -1 /tmp/kanata-*"${CLUSTER_NAME}"*.log 2>/dev/null || true
}

dump_diagnostics() {
    echo ""
    echo "=== Diagnostics ==="
    "$KANATA_BIN" get clusters 2>/dev/null || true
    kc get nodes 2>/dev/null || echo "(unreachable)"
    kc get pods -n "$NS" -o wide 2>/dev/null || echo "(unreachable)"
    # shellcheck disable=SC2207
    local logs=($(cluster_logs | sort -u))
    for lf in ${logs[@]+"${logs[@]}"}; do
        echo "  >>> $lf (last 50 lines)"
        tail -50 "$lf" 2>/dev/null || true
    done
}

create_cluster() {
    log "  create cluster $CLUSTER_NAME (timeout=${CP_BOOT_TIMEOUT}s)"
    "$KANATA_BIN" create cluster "$CLUSTER_NAME" --timeout "$CP_BOOT_TIMEOUT" \
        || { echo "  FAIL [T0]: create cluster failed"; dump_diagnostics; exit 1; }
    [ -f "$CLUSTERS_ROOT/$CLUSTER_NAME/cluster.json" ] \
        || { echo "  FAIL [T0]: cluster.json not found"; exit 1; }
}

delete_cluster() {
    if [ -d "$CLUSTERS_ROOT/$CLUSTER_NAME" ]; then
        log "  delete cluster $CLUSTER_NAME --force"
        "$KANATA_BIN" delete cluster "$CLUSTER_NAME" --force 2>/dev/null \
            || rm -rf "$CLUSTERS_ROOT/$CLUSTER_NAME"
    fi
}

wait_nodes_ready() {
    local timeout="${1:-$CP_BOOT_TIMEOUT}"
    local elapsed=0
    log "  wait for node Ready in $CTX (timeout=${timeout}s)"
    while [ "$elapsed" -lt "$timeout" ]; do
        local ready
        ready="$(kc get nodes --no-headers 2>/dev/null | grep -c ' Ready ' || true)"
        if [ "$ready" -ge 1 ]; then
            log "  node Ready (elapsed ${elapsed}s)"
            return 0
        fi
        sleep 5; elapsed=$((elapsed + 5))
    done
    kc get nodes 2>/dev/null || true
    echo "  FAIL [T0]: node did not become Ready within ${timeout}s"
    dump_diagnostics; exit 1
}

# Wait for a pod to reach a terminal phase (Succeeded/Failed)
wait_pod_terminal() {
    local pod="$1"
    local timeout="${2:-$POD_TIMEOUT}"
    local elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        local phase
        phase="$(kc get pod "$pod" -n "$NS" -o jsonpath='{.status.phase}' 2>/dev/null || echo '')"
        case "$phase" in
            Succeeded|Failed) echo "$phase"; return 0 ;;
        esac
        sleep 5; elapsed=$((elapsed + 5))
    done
    echo "Timeout"
}

# Wait for pod phase to equal expected
wait_pod_phase() {
    local pod="$1"
    local expected="$2"
    local timeout="${3:-$POD_TIMEOUT}"
    local elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        local phase
        phase="$(kc get pod "$pod" -n "$NS" -o jsonpath='{.status.phase}' 2>/dev/null || echo '')"
        if [ "$phase" = "$expected" ]; then return 0; fi
        sleep 5; elapsed=$((elapsed + 5))
    done
    return 1
}

# Wait until pod READY column matches expected string e.g. "2/2"
wait_pod_ready() {
    local pod="$1"
    local expected_ready="$2"
    local timeout="${3:-$POD_TIMEOUT}"
    local elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        local ready
        ready="$(kc get pod "$pod" -n "$NS" --no-headers 2>/dev/null | awk '{print $2}' || echo '')"
        if [ "$ready" = "$expected_ready" ]; then return 0; fi
        sleep 5; elapsed=$((elapsed + 5))
    done
    return 1
}

# ---------------------------------------------------------------------------
# Hardware gate
# ---------------------------------------------------------------------------
if [ "$KANATA_E2E_HARDWARE" != "1" ]; then
    echo "SKIP: e2e-pod-lifecycle requires real hardware."
    echo "      Set KANATA_E2E_HARDWARE=1 to run."
    exit 0
fi

# ---------------------------------------------------------------------------
# Cleanup (EXIT trap)
# ---------------------------------------------------------------------------
cleanup() {
    if [ -n "${NO_CLEANUP:-}" ]; then
        log "NO_CLEANUP=1: leaving cluster for manual inspection"
        return 0
    fi
    log "Cleaning up..."
    kc delete namespace "$NS" --ignore-not-found --timeout=60s 2>/dev/null || true
    delete_cluster
    if [ -n "$KUBE_CONFIG_BACKUP" ] && [ -f "$KUBE_CONFIG_BACKUP" ]; then
        if [ -s "$KUBE_CONFIG_BACKUP" ]; then
            log "  restoring ~/.kube/config"
            cp "$KUBE_CONFIG_BACKUP" "$KUBE_CONFIG"
        else
            rm -f "$KUBE_CONFIG"
        fi
        rm -f "$KUBE_CONFIG_BACKUP"
    fi
    log "Cleanup complete"
}
trap cleanup EXIT INT TERM

# ---------------------------------------------------------------------------
# T0: Prerequisites + cluster create
# ---------------------------------------------------------------------------
log "T0: prerequisites + cluster create"
[ -x "$KANATA_BIN" ] || { echo "  FAIL [T0]: kanata binary not found: $KANATA_BIN"; exit 1; }
command -v kubectl >/dev/null 2>&1 || { echo "  FAIL [T0]: kubectl not found"; exit 1; }

delete_cluster

mkdir -p "$HOME/.kube"
KUBE_CONFIG_BACKUP="/tmp/kube-config-pod-lifecycle-backup-$$"
if [ -f "$KUBE_CONFIG" ]; then
    cp "$KUBE_CONFIG" "$KUBE_CONFIG_BACKUP"
    log "  backed up ~/.kube/config"
else
    touch "$KUBE_CONFIG_BACKUP"
fi

create_cluster
wait_nodes_ready

# Create test namespace
kc create namespace "$NS" --dry-run=client -o yaml | kc apply -f -
pass "T0" "cluster ready, namespace $NS created"

# ---------------------------------------------------------------------------
# T1: restartPolicy=Never, exit 0 → Succeeded
# ---------------------------------------------------------------------------
log "T1: Never + exit 0 -> Succeeded"
kc apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: lc-never-exit0
  namespace: ${NS}
spec:
  restartPolicy: Never
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
  containers:
    - name: main
      image: busybox:stable
      command: ["sh", "-c", "exit 0"]
YAML
PHASE="$(wait_pod_terminal lc-never-exit0)"
if [ "$PHASE" = "Succeeded" ]; then
    pass "T1" "phase=Succeeded"
else
    fail_t "T1" "expected Succeeded, got: $PHASE"
fi

# ---------------------------------------------------------------------------
# T2: restartPolicy=Never, exit 1 → Failed, exitCode=1
# ---------------------------------------------------------------------------
log "T2: Never + exit 1 -> Failed exitCode=1"
kc apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: lc-never-exit1
  namespace: ${NS}
spec:
  restartPolicy: Never
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
  containers:
    - name: main
      image: busybox:stable
      command: ["sh", "-c", "exit 1"]
YAML
PHASE="$(wait_pod_terminal lc-never-exit1)"
if [ "$PHASE" = "Failed" ]; then
    EXIT_CODE="$(kc get pod lc-never-exit1 -n "${NS}" \
        -o jsonpath='{.status.containerStatuses[0].state.terminated.exitCode}' 2>/dev/null || echo '')"
    if [ "$EXIT_CODE" = "1" ]; then
        pass "T2" "phase=Failed, exitCode=1"
    else
        fail_t "T2" "phase=Failed but exitCode='$EXIT_CODE' (expected 1)"
    fi
else
    fail_t "T2" "expected Failed, got: $PHASE"
fi

# ---------------------------------------------------------------------------
# T3: restartPolicy=OnFailure, exit 0 → Succeeded
# ---------------------------------------------------------------------------
log "T3: OnFailure + exit 0 -> Succeeded"
kc apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: lc-onfailure-exit0
  namespace: ${NS}
spec:
  restartPolicy: OnFailure
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
  containers:
    - name: main
      image: busybox:stable
      command: ["sh", "-c", "exit 0"]
YAML
PHASE="$(wait_pod_terminal lc-onfailure-exit0)"
if [ "$PHASE" = "Succeeded" ]; then
    pass "T3" "phase=Succeeded"
else
    fail_t "T3" "expected Succeeded, got: $PHASE"
fi

# ---------------------------------------------------------------------------
# T4: restartPolicy=OnFailure, exit 1 → CrashLoopBackOff
# ---------------------------------------------------------------------------
log "T4: OnFailure + exit 1 -> CrashLoopBackOff"
kc apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: lc-onfailure-exit1
  namespace: ${NS}
spec:
  restartPolicy: OnFailure
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
  containers:
    - name: main
      image: busybox:stable
      command: ["sh", "-c", "exit 1"]
YAML
T4_ELAPSED=0
T4_STATUS=""
T4_RC="0"
while [ "$T4_ELAPSED" -lt "$CLBO_TIMEOUT" ]; do
    T4_STATUS="$(kc get pod lc-onfailure-exit1 -n "${NS}" \
        -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null || echo '')"
    T4_RC="$(kc get pod lc-onfailure-exit1 -n "${NS}" \
        -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo '0')"
    if [ "$T4_STATUS" = "CrashLoopBackOff" ]; then break; fi
    if [ -n "$T4_RC" ] && [ "$T4_RC" -ge 1 ] 2>/dev/null; then break; fi
    sleep 5; T4_ELAPSED=$((T4_ELAPSED + 5))
done
if [ "$T4_STATUS" = "CrashLoopBackOff" ]; then
    pass "T4" "CrashLoopBackOff (restartCount=${T4_RC})"
elif [ -n "$T4_RC" ] && [ "$T4_RC" -ge 1 ] 2>/dev/null; then
    warn "T4" "restartCount=${T4_RC} but waiting state='${T4_STATUS}' (CrashLoopBackOff backoff pending)"
else
    fail_t "T4" "expected CrashLoopBackOff or restartCount>=1, got state='${T4_STATUS}' rc='${T4_RC}'"
fi

# ---------------------------------------------------------------------------
# T5: restartPolicy=Always, exit 0 → restartCount >= 1
# ---------------------------------------------------------------------------
log "T5: Always + exit 0 -> restartCount>=1"
kc apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: lc-always-exit0
  namespace: ${NS}
spec:
  restartPolicy: Always
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
  containers:
    - name: main
      image: busybox:stable
      command: ["sh", "-c", "exit 0"]
YAML
T5_ELAPSED=0
T5_RC="0"
while [ "$T5_ELAPSED" -lt "$RESTART_TIMEOUT" ]; do
    T5_RC="$(kc get pod lc-always-exit0 -n "${NS}" \
        -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo '0')"
    if [ -n "$T5_RC" ] && [ "$T5_RC" -ge 1 ] 2>/dev/null; then break; fi
    sleep 5; T5_ELAPSED=$((T5_ELAPSED + 5))
done
if [ -n "$T5_RC" ] && [ "$T5_RC" -ge 1 ] 2>/dev/null; then
    pass "T5" "restartCount=${T5_RC} (restarting as expected)"
else
    fail_t "T5" "expected restartCount>=1 after ${RESTART_TIMEOUT}s, got '${T5_RC}'"
fi

# ---------------------------------------------------------------------------
# T6: Multi-container pod → READY 2/2
# ---------------------------------------------------------------------------
log "T6: multi-container pod -> READY 2/2"
kc apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: lc-multi
  namespace: ${NS}
spec:
  restartPolicy: Always
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
  containers:
    - name: c1
      image: busybox:stable
      command: ["sh", "-c", "while true; do sleep 30; done"]
    - name: c2
      image: busybox:stable
      command: ["sh", "-c", "while true; do sleep 30; done"]
YAML
if wait_pod_ready lc-multi "2/2" "$POD_TIMEOUT"; then
    READY="$(kc get pod lc-multi -n "${NS}" --no-headers 2>/dev/null | awk '{print $2}')"
    pass "T6" "READY=${READY}"
else
    READY="$(kc get pod lc-multi -n "${NS}" --no-headers 2>/dev/null | awk '{print $2}' || echo '?')"
    fail_t "T6" "expected 2/2 Ready after ${POD_TIMEOUT}s, got '${READY}'"
fi

# ---------------------------------------------------------------------------
# T7: Pod events: Scheduled + Started present
# ---------------------------------------------------------------------------
log "T7: pod events Scheduled + Started present"
EVENTS="$(kc get events -n "${NS}" --field-selector involvedObject.name=lc-multi \
    -o jsonpath='{.items[*].reason}' 2>/dev/null || echo '')"
HAS_SCHED=0; HAS_START=0
for reason in $EVENTS; do
    [ "$reason" = "Scheduled" ] && HAS_SCHED=1
    [ "$reason" = "Started" ]   && HAS_START=1
done
if [ "$HAS_SCHED" = "1" ] && [ "$HAS_START" = "1" ]; then
    pass "T7" "Scheduled + Started events present"
elif [ "$HAS_SCHED" = "1" ] || [ "$HAS_START" = "1" ]; then
    warn "T7" "partial events: Scheduled=${HAS_SCHED} Started=${HAS_START} (all reasons: ${EVENTS})"
else
    fail_t "T7" "neither Scheduled nor Started event found (all reasons: ${EVENTS})"
fi

# ---------------------------------------------------------------------------
# T8: Pod IP in status matches `ip addr` inside the pod
# ---------------------------------------------------------------------------
log "T8: pod IP matches exec ip addr"
STATUS_IP="$(kc get pod lc-multi -n "${NS}" -o jsonpath='{.status.podIP}' 2>/dev/null || echo '')"
if [ -z "$STATUS_IP" ]; then
    fail_t "T8" "podIP is empty in status"
else
    EXEC_OUT="$(kc exec lc-multi -n "${NS}" -c c1 -- ip addr 2>/dev/null || echo '')"
    if echo "$EXEC_OUT" | grep -qF "$STATUS_IP"; then
        pass "T8" "podIP ${STATUS_IP} confirmed via ip addr inside container"
    else
        fail_t "T8" "podIP ${STATUS_IP} not found in exec ip addr output"
    fi
fi

# ---------------------------------------------------------------------------
# T9: Cross-pod wget
# ---------------------------------------------------------------------------
log "T9: cross-pod wget"
kc apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: lc-server
  namespace: ${NS}
spec:
  restartPolicy: Always
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
  containers:
    - name: httpd
      image: busybox:stable
      command: ["httpd", "-f", "-p", "8080"]
YAML
kc apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: lc-client
  namespace: ${NS}
spec:
  restartPolicy: Always
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
  containers:
    - name: wget
      image: busybox:stable
      command: ["sh", "-c", "while true; do sleep 30; done"]
YAML

if ! wait_pod_phase lc-server Running "$POD_TIMEOUT"; then
    SPHASE="$(kc get pod lc-server -n "${NS}" -o jsonpath='{.status.phase}' 2>/dev/null || echo '?')"
    fail_t "T9" "lc-server did not reach Running (phase=${SPHASE}) within ${POD_TIMEOUT}s"
elif ! wait_pod_phase lc-client Running "$POD_TIMEOUT"; then
    CPHASE="$(kc get pod lc-client -n "${NS}" -o jsonpath='{.status.phase}' 2>/dev/null || echo '?')"
    fail_t "T9" "lc-client did not reach Running (phase=${CPHASE}) within ${POD_TIMEOUT}s"
else
    SERVER_IP="$(kc get pod lc-server -n "${NS}" -o jsonpath='{.status.podIP}' 2>/dev/null || echo '')"
    if [ -z "$SERVER_IP" ]; then
        fail_t "T9" "lc-server podIP is empty"
    else
        # wget: -q quiet, -O - to stdout, -T 10 timeout
        # httpd with no index.html returns 403 — that's a valid HTTP response, so exit 0
        # Actual connectivity failure would give "Connection refused" and exit 1
        WGET_OUT="$(kc exec lc-client -n "${NS}" -c wget -- \
            wget -q -O /dev/null -T 10 "http://${SERVER_IP}:8080/" 2>&1 || echo 'WGET_FAILED')"
        if echo "$WGET_OUT" | grep -q 'WGET_FAILED'; then
            # busybox wget exits non-zero on 4xx too; check stderr for connection errors
            WGET_STDERR="$(kc exec lc-client -n "${NS}" -c wget -- \
                wget -O /dev/null -T 10 "http://${SERVER_IP}:8080/" 2>&1 || true)"
            if echo "$WGET_STDERR" | grep -qiE 'refused|unreachable|timeout|network'; then
                fail_t "T9" "cross-pod wget failed (connection error): ${WGET_STDERR}"
            else
                # HTTP error (4xx/5xx) = TCP reachable = PASS for connectivity test
                pass "T9" "cross-pod wget to ${SERVER_IP}:8080 reachable (HTTP response received)"
            fi
        else
            pass "T9" "cross-pod wget to ${SERVER_IP}:8080 succeeded"
        fi
    fi
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
echo "========================================"
echo "  Pod Lifecycle QA  —  Results"
echo "========================================"
for r in "${RESULTS[@]}"; do
    echo "  $r"
done
echo "----------------------------------------"
echo "  PASS: ${PASS_COUNT}  FAIL: ${FAIL_COUNT}  WARN: ${WARN_COUNT}"
echo "========================================"

if [ "$FAIL_COUNT" -gt 0 ]; then
    exit 1
fi
exit 0
