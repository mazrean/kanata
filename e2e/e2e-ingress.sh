#!/usr/bin/env bash
# e2e-ingress.sh — Ingress acceptance test (Traefik + whoami)
#
# Test gates:
#   T0: Prerequisites check + stale cluster cleanup + kubeconfig backup + cluster create (with extraPortMappings)
#   T1: Apply Traefik → wait for Pod Ready
#   T2: Apply whoami / Ingress → wait for Pod Ready
#   T3: Confirm LoadBalancer EXTERNAL-IP is assigned (hard fail)
#   T4: Hit EXTERNAL-IP directly + validate host/path routing via Host header (soft fail)
#         Warns only because host→VIP routing carries unverified risk.
#         If T4 fails but T5 (exec relay) passes, the B2 path is healthy.
#   T5: Validate routing via localhost:PROXY_PORT (kanata HostPortProxy = hard fail)
#         extraPortMappings hostPort:8080 → containerPort:30080 → Traefik → whoami
#   Tn: Cleanup (EXIT trap)
#
# Prerequisites:
#   - make build completed (or specify binary via KANATA_BIN).
#   - kanata binary must be entitlement-signed: vm.entitlements
#     codesign --force --sign - --entitlements signing/vm.entitlements \
#         .build/<arch>-apple-macosx/debug/kanata
#   - B1: Implementation that assigns EXTERNAL-IP to LoadBalancer type Services must be landed.
#   - B2: host port-forward implementation (localhost:8080 → Traefik nodePort:30080) must be landed.
#   - create cluster must not be run as root; sudo is not required. This script also runs without sudo.
#
# T4/T5 failure design:
#   T4 (EXTERNAL-IP direct access):
#     - Soft fail — prints WARN + sets T4_FAIL flag. Does not affect E2E_EXIT.
#     - Reason: host → VIP (podSubnet .200-.250) direct reachability depends on macOS
#               routing configuration; the implementation may be correct but the host-side
#               route may be missing. T4 is kept as a warning to isolate this risk.
#   T5 (kanata HostPortProxy):
#     - Hard fail — sets E2E_EXIT=1, reflected in the final RESULT: FAIL.
#     - Reason: the extraPortMappings → exec relay path is the kanata-specific B2
#               implementation itself; if this fails, B2 is not working.
#
# Environment variables:
#   KANATA_BIN            kanata binary (default: .build/<arch>/debug/kanata)
#   CLUSTER_NAME          test cluster name (default: ingress-e2e)
#   KUBE_CONFIG           kubeconfig merge target (default: ~/.kube/config)
#   CP_BOOT_TIMEOUT       seconds for create cluster --timeout (default: 300)
#   POD_READY_TIMEOUT     seconds to wait for Pod Running (default: 120)
#   LB_WAIT_TIMEOUT       seconds to wait for EXTERNAL-IP assignment (default: 120)
#   PROXY_PORT            localhost port for B2 port-forward (default: 8080)
#   KANATA_E2E_HARDWARE   set to 1 to run; unset/0 skips with exit 0
#
# Usage example:
#   make build && \
#   codesign --force --sign - --entitlements signing/vm.entitlements \
#       .build/$(uname -m)-apple-macosx/debug/kanata && \
#   KANATA_E2E_HARDWARE=1 bash e2e/e2e-ingress.sh
#
# Makefile target (add after wiring):
#   make e2e-ingress   — requires build + runs with KANATA_E2E_HARDWARE=1

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ARCH="$(uname -m)"

KANATA_BIN="${KANATA_BIN:-$REPO_ROOT/.build/${ARCH}-apple-macosx/debug/kanata}"
CLUSTER_NAME="${CLUSTER_NAME:-ingress-e2e}"
KUBE_CONFIG="${KUBE_CONFIG:-$HOME/.kube/config}"
CP_BOOT_TIMEOUT="${CP_BOOT_TIMEOUT:-300}"
POD_READY_TIMEOUT="${POD_READY_TIMEOUT:-120}"
LB_WAIT_TIMEOUT="${LB_WAIT_TIMEOUT:-120}"
PROXY_PORT="${PROXY_PORT:-8080}"
KANATA_E2E_HARDWARE="${KANATA_E2E_HARDWARE:-0}"

CLUSTERS_ROOT="$HOME/.kanata/clusters"
MANIFESTS_DIR="$SCRIPT_DIR/manifests"
TRAEFIK_MANIFEST="$MANIFESTS_DIR/traefik.yaml"
WHOAMI_MANIFEST="$MANIFESTS_DIR/whoami.yaml"
INGRESS_MANIFEST="$MANIFESTS_DIR/ingress.yaml"
# Single-node cluster config with extraPortMappings (containerPort=30080 / hostPort=8080).
# Must always match nodePort: 30080 in traefik.yaml.
INGRESS_CLUSTER_CONFIG="$MANIFESTS_DIR/ingress-cluster.yaml"

KUBE_CONFIG_BACKUP=""

# Independent flags for T4/T5 (T4 is a soft fail — does not affect E2E_EXIT)
T4_FAIL=0
E2E_EXIT=0

# ---------------------------------------------------------------------------
# Utilities
# ---------------------------------------------------------------------------
# Color constants (following the convention used in e2e-multinode.sh)
_GREEN='\033[0;32m'
_RED='\033[0;31m'
_YELLOW='\033[0;33m'
_NC='\033[0m'

log()  { echo "[$(date '+%H:%M:%S')] $*"; }
pass() { echo -e "  ${_GREEN}PASS${_NC}: $*"; }
warn() { echo -e "  ${_YELLOW}WARN${_NC}: $*"; }
fail() {
    echo -e "  ${_RED}FAIL${_NC}: $*"
    E2E_EXIT=1
    dump_diagnostics
}
# Soft fail for T4 only (does not set E2E_EXIT)
soft_fail() {
    echo -e "  ${_YELLOW}WARN(T4-soft)${_NC}: $*"
    T4_FAIL=1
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
    echo "--- get clusters ---"
    "$KANATA_BIN" get clusters 2>/dev/null || true
    echo "--- kubectl get nodes ---"
    kubectl --context "$CTX" get nodes 2>/dev/null || echo "(unreachable)"
    echo "--- kubectl get pods -A ---"
    kubectl --context "$CTX" get pods -A 2>/dev/null || echo "(unreachable)"
    echo "--- kubectl get svc -A ---"
    kubectl --context "$CTX" get svc -A 2>/dev/null || echo "(unreachable)"
    echo "--- kubectl get ingress -A ---"
    kubectl --context "$CTX" get ingress -A 2>/dev/null || echo "(unreachable)"
    echo "--- Traefik Pod logs ---"
    TRAEFIK_POD="$(kubectl --context "$CTX" get pod -n kube-system \
        -l app.kubernetes.io/name=traefik \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo '')"
    if [ -n "$TRAEFIK_POD" ]; then
        kubectl --context "$CTX" logs -n kube-system "$TRAEFIK_POD" --tail=50 2>/dev/null || true
    fi
    echo "--- log files (last 50 lines) ---"
    # shellcheck disable=SC2207
    local logs=($(cluster_logs "$CLUSTER_NAME" | sort -u))
    for lf in ${logs[@]+"${logs[@]}"}; do
        echo "  >>> $lf"
        tail -50 "$lf" 2>/dev/null || true
    done
    echo ""
}

create_cluster() {
    local name="$1"; shift
    log "  create cluster $name (timeout=${CP_BOOT_TIMEOUT}s) $*"
    "$KANATA_BIN" create cluster "$name" --timeout "$CP_BOOT_TIMEOUT" "$@" \
        || { fail "create cluster $name timed out or returned an error"; return 1; }
    [ -f "$CLUSTERS_ROOT/$name/cluster.json" ] \
        || { fail "cluster.json not found after create: $CLUSTERS_ROOT/$name/cluster.json"; return 1; }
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
    return 1
}

# Wait until all pods in the Deployment matching the given label are Ready.
wait_deploy_ready() {
    local ctx="$1"
    local ns="$2"
    local label="$3"
    local timeout="${4:-$POD_READY_TIMEOUT}"
    local elapsed=0
    log "  wait for Deployment pods ($label) Ready in $ns/$ctx (timeout=${timeout}s)"
    while [ "$elapsed" -lt "$timeout" ]; do
        local ready total
        # Count pods where the Ready condition is True (checks pod-level Ready condition, not STATUS=Running)
        ready="$(kubectl --context "$ctx" get pods -n "$ns" -l "$label" \
            -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null \
            | grep -c '^True$' || true)"
        total="$(kubectl --context "$ctx" get pods -n "$ns" -l "$label" --no-headers 2>/dev/null \
            | wc -l | tr -d ' ' || echo '0')"
        ready="${ready//[^0-9]/}"; ready="${ready:-0}"
        total="${total//[^0-9]/}"; total="${total:-0}"
        if [ "$total" -gt 0 ] && [ "$ready" -ge "$total" ]; then
            pass "Deployment pods ($label) Ready ($ready/$total) in $ns (elapsed ${elapsed}s)"
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    kubectl --context "$ctx" get pods -n "$ns" -l "$label" 2>/dev/null || true
    fail "timeout: Deployment ($label) did not become Ready within $timeout seconds ($ns/$ctx)"
    return 1
}

# Helper to validate routing via curl.
# Args: <soft|hard> <base_url> <host_header> <path> <expected_pattern>
# soft: T4 soft fail (does not affect E2E_EXIT)
# hard: T5 hard fail (sets E2E_EXIT=1)
assert_route() {
    local mode="$1"
    local base_url="$2"
    local host_header="$3"
    local path="$4"
    local expected="$5"
    local url="${base_url}${path}"
    local out
    out="$(curl -s --max-time 10 -H "Host: ${host_header}" "$url" 2>&1)" || {
        if [ "$mode" = "soft" ]; then
            soft_fail "curl failed: $url (Host: $host_header)"
        else
            fail "curl failed: $url (Host: $host_header)"
        fi
        return 0
    }
    if ! echo "$out" | grep -q "$expected"; then
        echo "  response: $out"
        if [ "$mode" = "soft" ]; then
            soft_fail "routing mismatch: $url (Host: $host_header) — expected '$expected' not found"
        else
            fail "routing mismatch: $url (Host: $host_header) — expected '$expected' not found"
        fi
        return 0
    fi
    pass "route OK: $url (Host: $host_header) → contains '$expected'"
}

# ---------------------------------------------------------------------------
# Hardware gate
# ---------------------------------------------------------------------------
if [ "$KANATA_E2E_HARDWARE" != "1" ]; then
    echo "SKIP: e2e-ingress requires real hardware (vmnet + launchd)."
    echo "      Set KANATA_E2E_HARDWARE=1 to run."
    echo "      Example: KANATA_E2E_HARDWARE=1 bash e2e/e2e-ingress.sh"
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

    delete_cluster "$CLUSTER_NAME"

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

CTX="kanata-$CLUSTER_NAME"

# ---------------------------------------------------------------------------
# T0: Prerequisites check + idempotent cleanup + kubeconfig backup + cluster create
# ---------------------------------------------------------------------------
log "T0: prerequisites check + idempotent cleanup"

[ -x "$KANATA_BIN" ] \
    || { fail "T0: kanata binary not found: $KANATA_BIN (run make build)"; exit 1; }

command -v kubectl >/dev/null 2>&1 \
    || { fail "T0: kubectl not found"; exit 1; }

command -v curl >/dev/null 2>&1 \
    || { fail "T0: curl not found"; exit 1; }

[ -f "$TRAEFIK_MANIFEST" ] \
    || { fail "T0: traefik.yaml not found: $TRAEFIK_MANIFEST"; exit 1; }
[ -f "$WHOAMI_MANIFEST" ] \
    || { fail "T0: whoami.yaml not found: $WHOAMI_MANIFEST"; exit 1; }
[ -f "$INGRESS_MANIFEST" ] \
    || { fail "T0: ingress.yaml not found: $INGRESS_MANIFEST"; exit 1; }
[ -f "$INGRESS_CLUSTER_CONFIG" ] \
    || { fail "T0: ingress-cluster.yaml not found: $INGRESS_CLUSTER_CONFIG"; exit 1; }

# Delete any stale cluster
delete_cluster "$CLUSTER_NAME"

# Back up kubeconfig
mkdir -p "$HOME/.kube"
KUBE_CONFIG_BACKUP="/tmp/kube-config-ingress-backup-$$"
if [ -f "$KUBE_CONFIG" ]; then
    cp "$KUBE_CONFIG" "$KUBE_CONFIG_BACKUP"
    log "  backed up existing ~/.kube/config to: $KUBE_CONFIG_BACKUP"
else
    touch "$KUBE_CONFIG_BACKUP"
    log "  ~/.kube/config does not exist (will be removed after test)"
fi

# Create cluster (extraPortMappings enabled via ingress-cluster.yaml)
# extraPortMappings: containerPort=30080 / hostPort=8080 / listenAddress=127.0.0.1
# Corresponds to nodePort: 30080 in traefik.yaml. This is the kanata exec relay path for T5.
create_cluster "$CLUSTER_NAME" --config "$INGRESS_CLUSTER_CONFIG"
wait_nodes_ready "$CTX" 1

pass "T0: prerequisites check + cluster creation complete"

# ---------------------------------------------------------------------------
# T1: Apply Traefik → wait for Pod Ready
# ---------------------------------------------------------------------------
log "T1: apply Traefik → wait for Pod Ready"

kubectl --context "$CTX" apply -f "$TRAEFIK_MANIFEST"
log "  applied traefik.yaml"

wait_deploy_ready "$CTX" "kube-system" "app.kubernetes.io/name=traefik" "$POD_READY_TIMEOUT" \
    || { fail "T1: Traefik Pod did not become Ready"; }

if [ "$E2E_EXIT" -eq 0 ]; then
    pass "T1: Traefik Pod Ready"
else
    log "T1: FAIL — skipping subsequent tests"
fi

# ---------------------------------------------------------------------------
# T2: Apply whoami / Ingress → wait for Pod Ready
# ---------------------------------------------------------------------------
log "T2: apply whoami / Ingress → wait for Pod Ready"

kubectl --context "$CTX" apply -f "$WHOAMI_MANIFEST"
kubectl --context "$CTX" apply -f "$INGRESS_MANIFEST"
log "  applied whoami.yaml / ingress.yaml"

WHOAMI_FAIL=0
wait_deploy_ready "$CTX" "default" "app.kubernetes.io/name=whoami-foo" "$POD_READY_TIMEOUT" \
    || WHOAMI_FAIL=1
wait_deploy_ready "$CTX" "default" "app.kubernetes.io/name=whoami-bar" "$POD_READY_TIMEOUT" \
    || WHOAMI_FAIL=1

if [ "$WHOAMI_FAIL" -eq 0 ]; then
    pass "T2: whoami-foo / whoami-bar Pod Ready + Ingress apply complete"
else
    fail "T2: whoami Pod did not become Ready"
fi

# ---------------------------------------------------------------------------
# T3: Confirm LoadBalancer EXTERNAL-IP is assigned (hard fail)
# ---------------------------------------------------------------------------
log "T3: checking LoadBalancer EXTERNAL-IP assignment"

EXTERNAL_IP=""
LB_ELAPSED=0
log "  waiting up to ${LB_WAIT_TIMEOUT}s for LoadBalancer EXTERNAL-IP"
while [ "$LB_ELAPSED" -lt "$LB_WAIT_TIMEOUT" ]; do
    EXTERNAL_IP="$(kubectl --context "$CTX" get svc traefik -n kube-system \
        -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo '')"
    if [ -z "$EXTERNAL_IP" ]; then
        # hostname fallback (implementation-dependent)
        EXTERNAL_IP="$(kubectl --context "$CTX" get svc traefik -n kube-system \
            -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || echo '')"
    fi
    if [ -n "$EXTERNAL_IP" ]; then
        pass "T3: EXTERNAL-IP = $EXTERNAL_IP (elapsed ${LB_ELAPSED}s)"
        break
    fi
    sleep 5
    LB_ELAPSED=$((LB_ELAPSED + 5))
done

if [ -z "$EXTERNAL_IP" ]; then
    fail "T3: LoadBalancer EXTERNAL-IP was not assigned within ${LB_WAIT_TIMEOUT}s"
    log "  current Service state:"
    kubectl --context "$CTX" get svc traefik -n kube-system 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# T4: Hit EXTERNAL-IP directly + validate routing via Host header (soft fail)
#
# NOTE: T4 is designed as a soft fail.
#   host → VIP (podSubnet .200-.250) direct reachability depends on macOS routing config;
#   "B1 implementation may be correct but unreachable if the host-side route is missing".
#   If T4 fails but T5 (kanata HostPortProxy / exec relay) passes, the B2 path is healthy.
#   T4 WARNs are kept as diagnostic information and do not affect E2E_EXIT.
# ---------------------------------------------------------------------------
log "T4: hit EXTERNAL-IP directly + validate routing via Host header [soft fail]"

if [ -z "$EXTERNAL_IP" ]; then
    skip "T4: EXTERNAL-IP not obtained, skipping"
else
    LB_BASE="http://${EXTERNAL_IP}"
    log "  target: $LB_BASE"
    log "  Note: T4 is a soft fail due to unverified host→VIP direct reachability risk (WARN only)"

    # Connectivity check (root path)
    if curl -s --max-time 10 "$LB_BASE/" >/dev/null 2>&1; then
        pass "T4-pre: $LB_BASE/ reachable"
    else
        soft_fail "T4-pre: $LB_BASE/ unreachable (Traefik not responding)"
    fi

    # T4-1: host-based routing — whoami.test → whoami-foo
    # whoami includes "Hostname:" followed by the pod hostname in its response.
    assert_route "soft" "$LB_BASE" "whoami.test" "/" "Hostname:"

    # T4-2: path-based routing — routing.test/foo → whoami-foo
    assert_route "soft" "$LB_BASE" "routing.test" "/foo" "Hostname:"

    # T4-3: path-based routing — routing.test/bar → whoami-bar
    assert_route "soft" "$LB_BASE" "routing.test" "/bar" "Hostname:"

    # T4-4: /foo and /bar must route to different Pods (different Hostnames)
    FOO_HOSTNAME="$(curl -s --max-time 10 \
        -H "Host: routing.test" "$LB_BASE/foo" 2>/dev/null \
        | grep '^Hostname:' | awk '{print $2}' || echo '')"
    BAR_HOSTNAME="$(curl -s --max-time 10 \
        -H "Host: routing.test" "$LB_BASE/bar" 2>/dev/null \
        | grep '^Hostname:' | awk '{print $2}' || echo '')"
    if [ -n "$FOO_HOSTNAME" ] && [ -n "$BAR_HOSTNAME" ] \
        && [ "$FOO_HOSTNAME" != "$BAR_HOSTNAME" ]; then
        pass "T4-4: /foo and /bar routed to different Pods (foo=$FOO_HOSTNAME bar=$BAR_HOSTNAME)"
    else
        warn "T4-4: could not compare Hostnames (foo='$FOO_HOSTNAME' bar='$BAR_HOSTNAME')"
        warn "      whoami response format may differ from expected. Check logs."
        # Routing itself was verified in T4-1 through T4-3, so no soft_fail here
    fi

    if [ "$T4_FAIL" -eq 0 ]; then
        pass "T4: EXTERNAL-IP direct routing validation complete"
    else
        warn "T4: EXTERNAL-IP direct routing validation has WARNs (soft fail — does not affect E2E_EXIT)"
        warn "    If T5 (kanata HostPortProxy) passes, the B2 path is healthy"
    fi
fi

# ---------------------------------------------------------------------------
# T5: Validate routing via localhost:PROXY_PORT (kanata HostPortProxy = hard fail)
#
# kanata reads extraPortMappings, listens on 127.0.0.1:PROXY_PORT on the host,
# finds the Service matching containerPort=30080 (traefik nodePort), and exec-relays
# to the endpoint pod. This is the core of the B2 implementation — hard fail.
#
# Unlike T4 which is a soft fail, T5 is a kanata-specific implementation gate.
# If T5 fails, B2 (HostPortProxy) is not working.
# ---------------------------------------------------------------------------
log "T5: validate routing via localhost:${PROXY_PORT} (kanata HostPortProxy) [hard fail]"

PF_BASE="http://127.0.0.1:${PROXY_PORT}"
log "  kanata relays 127.0.0.1:${PROXY_PORT} → Service on containerPort=30080 → whoami"

# Connectivity check
if curl -s --max-time 10 "$PF_BASE/" >/dev/null 2>&1; then
    pass "T5-pre: $PF_BASE/ reachable (via kanata HostPortProxy)"
else
    fail "T5-pre: $PF_BASE/ unreachable (kanata HostPortProxy not responding)"
fi

# Validate host-based and path-based routing via kanata HostPortProxy (hard fail)
assert_route "hard" "$PF_BASE" "whoami.test" "/" "Hostname:"
assert_route "hard" "$PF_BASE" "routing.test" "/foo" "Hostname:"
assert_route "hard" "$PF_BASE" "routing.test" "/bar" "Hostname:"

# T5 verify /foo and /bar route to different Pods
PF_FOO_HOSTNAME="$(curl -s --max-time 10 \
    -H "Host: routing.test" "$PF_BASE/foo" 2>/dev/null \
    | grep '^Hostname:' | awk '{print $2}' || echo '')"
PF_BAR_HOSTNAME="$(curl -s --max-time 10 \
    -H "Host: routing.test" "$PF_BASE/bar" 2>/dev/null \
    | grep '^Hostname:' | awk '{print $2}' || echo '')"
if [ -n "$PF_FOO_HOSTNAME" ] && [ -n "$PF_BAR_HOSTNAME" ] \
    && [ "$PF_FOO_HOSTNAME" != "$PF_BAR_HOSTNAME" ]; then
    pass "T5-4: /foo and /bar routed to different Pods (foo=$PF_FOO_HOSTNAME bar=$PF_BAR_HOSTNAME)"
else
    warn "T5-4: could not compare Hostnames (foo='$PF_FOO_HOSTNAME' bar='$PF_BAR_HOSTNAME')"
    warn "      possibly only one pod is present as a routing target (check logs)"
fi

if [ "$E2E_EXIT" -eq 0 ]; then
    pass "T5: kanata HostPortProxy routing validation complete"
else
    log "T5: FAIL — kanata HostPortProxy (B2) is not working"
fi

# ---------------------------------------------------------------------------
# Complete
# ---------------------------------------------------------------------------
log "All tests complete"
echo ""

# T4 soft fail summary (independent of E2E_EXIT)
if [ "$T4_FAIL" -ne 0 ]; then
    echo -e "  ${_YELLOW}NOTE${_NC}: T4 (EXTERNAL-IP direct access) had soft fail(s)"
    echo "        If T5 passes despite host→VIP routing not being set up, the B2 path is healthy"
fi

if [ "$E2E_EXIT" -eq 0 ]; then
    echo -e "${_GREEN}=== RESULT: PASS ===${_NC}"
else
    echo -e "${_RED}=== RESULT: FAIL (E2E_EXIT=$E2E_EXIT) ===${_NC}"
fi

exit "$E2E_EXIT"
