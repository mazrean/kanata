#!/usr/bin/env bash
# e2e-m23-multicluster-vmnet.sh — M23 acceptance test: consolidate vmnet reservations
#                                  per cluster to enable simultaneous multi-cluster operation
#
# Background (ADR-0022 / spike 07-m23-vmnet-census):
#   The old model consumed one vmnet reservation per pod (1 pod = 1 separate shim process),
#   resulting in ~7+N reservations per cluster. The macOS 26 system-wide
#   vmnet_network_create limit is 32 (the 33rd call returns 1001=VMNET_FAILURE).
#   M23 (option A) has a single per-cluster pod-host process own one network and host
#   all pod VMs within it, so reservations are cluster-scoped. Two simultaneous clusters
#   should now be well within the limit.
#   This script validates "2 clusters running concurrently + no vmnet exhaustion +
#   create→delete→create regression without reboot".
#
# Test scenarios:
#   T0: Prerequisites check + pre-delete stale clusters (idempotent) + kubeconfig backup
#   T1: Create dev cluster (BLOCK until CP ready)
#   T2: Create test cluster (BLOCK until CP ready) — dev must still be alive after the second create
#   T3: Verify both clusters running concurrently
#         - kubectl --context kanata-dev  get nodes → Ready
#         - kubectl --context kanata-test get nodes → Ready
#         - Both clusters: get pods -A shows apiserver/etcd/cm/scheduler/coredns Running
#         - kanata get clusters lists both dev and test
#   T4: Confirm no vmnet exhaustion
#         - grep each cluster's logs for 1001 / VMNET_FAILURE / exhaustion patterns
#         - (optional) measure remaining headroom via census spike cap to verify
#           "reservation count is cluster-order, not VM-order"
#   T5: create → delete → create regression (no reboot)
#         - delete dev → re-create dev under the same name → Ready, no 1001 errors
#   Tn: Cleanup (EXIT trap) — delete all clusters + restore kubeconfig + confirm contexts gone
#
# Hardware vs. automated classification:
#   This test requires real hardware (vmnet + launchd to start 2 cluster VMs simultaneously).
#   It runs only when KANATA_E2E_HARDWARE=1. If unset (default 0), prints a reason and exits 0.
#   Follows the HARDWARE gate pattern used in e2e-m21-multicluster.sh.
#
# Prerequisites:
#   - make build completed (or specify binary via KANATA_BIN). M23 changes including pod-host
#     must be built and signed.
#     Sign: codesign --force --sign - --entitlements signing/vm.entitlements <each binary>
#   - kanata-netd / pod-host must be entitlement-signed and not require sudo
#     (launchd gui/<uid> domain). create cluster must not be run as root.
#     This script also runs without sudo.
#   - Sufficient vmnet reservation headroom. If you hit exhaustion (1001) recently,
#     a reboot is required to recover.
#   - Write access to ~/.kube/config; read access to /tmp log files.
#
# Environment variables:
#   KANATA_BIN            kanata binary (default: repo .build/<arch>-apple-macosx/debug/kanata)
#   CLUSTER_DEV           first cluster name (default: dev)
#   CLUSTER_TEST          second cluster name (default: test)
#   KUBE_CONFIG           kubeconfig merge target (default: ~/.kube/config)
#   CP_BOOT_TIMEOUT       seconds passed to create cluster --timeout (default: 300)
#   CENSUS_BIN            (optional) spike-m23-vmnet-census binary; enables headroom measurement in T4
#   KANATA_E2E_HARDWARE   set to 1 to run; unset/0 skips with exit 0
#
# Usage example:
#   make build && \
#   codesign --force --sign - --entitlements signing/vm.entitlements \
#       .build/$(uname -m)-apple-macosx/debug/{kanata,kanata-netd,...} && \
#   KANATA_E2E_HARDWARE=1 bash e2e/e2e-m23-multicluster-vmnet.sh
#
# Expected runtime: roughly 5-10 minutes for 2-cluster CP startup + delete + regression cycle
#                   (depends on real VM boot speed).
#
# Warning (reboot risk on exhaustion):
#   vmnet reservations are not released on process death. Processes killed with SIGKILL
#   or that crash abnormally leak their reservations.
#   If this script is killed mid-run, reservations may remain and require a reboot to recover.
#   The EXIT trap runs "kanata delete cluster --force" (graceful) to minimize leaks,
#   but SIGKILL must be avoided.
#
# Makefile targets (already wired):
#   make e2e-m23           — requires build + runs with KANATA_E2E_HARDWARE=1
#   make e2e-m23-census    — includes spike-m23-census-build for headroom measurement

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ARCH="$(uname -m)"

KANATA_BIN="${KANATA_BIN:-$REPO_ROOT/.build/${ARCH}-apple-macosx/debug/kanata}"
CLUSTER_DEV="${CLUSTER_DEV:-dev}"
CLUSTER_TEST="${CLUSTER_TEST:-test}"
KUBE_CONFIG="${KUBE_CONFIG:-$HOME/.kube/config}"
CP_BOOT_TIMEOUT="${CP_BOOT_TIMEOUT:-300}"
CENSUS_BIN="${CENSUS_BIN:-}"
KANATA_E2E_HARDWARE="${KANATA_E2E_HARDWARE:-0}"

CLUSTERS_ROOT="$HOME/.kanata/clusters"

# Static pods expected to be resident on CP (namespace kube-system). These are checked for Running.
CP_COMPONENTS=(apiserver etcd controller-manager scheduler coredns)

# Log pattern indicating vmnet exhaustion
VMNET_EXHAUSTION_PATTERN='1001|VMNET_FAILURE|vmnet.*exhaust|network.*create.*fail|no.*headroom'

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

# Enumerate log files for the given cluster (currently: netd and node logs).
# Uses a broad glob so paths added or removed after pod-host integration are still captured.
cluster_logs() {
    local name="$1"
    # Known paths per LaunchdManager convention + glob all /tmp logs containing the cluster name.
    ls -1 \
        "/tmp/kanata-netd-${name}.log" \
        "/tmp/kanata-${name}.log" \
        2>/dev/null || true
    ls -1 /tmp/kanata-*"${name}"*.log 2>/dev/null || true
}

dump_diagnostics() {
    echo ""
    echo "=== Diagnostics ==="
    for c in "$CLUSTER_DEV" "$CLUSTER_TEST"; do
        echo "--- get clusters ---"
        "$KANATA_BIN" get clusters 2>/dev/null || true
        echo "--- [$c] logs (last 100 lines each) ---"
        # shellcheck disable=SC2207
        local logs=($(cluster_logs "$c" | sort -u))
        if [ "${#logs[@]}" -eq 0 ]; then
            echo "(no logs: $c)"
        else
            for lf in "${logs[@]}"; do
                echo "  >>> $lf"
                tail -100 "$lf" 2>/dev/null || echo "    (unreadable)"
            done
        fi
        echo "--- [$c] get pods -A ---"
        kubectl --context "kanata-$c" get pods -A 2>/dev/null || echo "(unreachable)"
        echo ""
    done
    echo "--- ~/.kube/config ---"
    cat "$KUBE_CONFIG" 2>/dev/null || echo "(file not found)"
    echo "--- ~/.kanata/clusters/ ---"
    ls -la "$CLUSTERS_ROOT/" 2>/dev/null || echo "(directory not found)"
    echo ""
}

# Assert that the given cluster's logs contain no vmnet exhaustion indicators.
assert_no_vmnet_exhaustion() {
    local name="$1"
    local ctx="$2"   # string describing which phase this check is for
    # shellcheck disable=SC2207
    local logs=($(cluster_logs "$name" | sort -u))
    if [ "${#logs[@]}" -eq 0 ]; then
        log "  WARN: [$name] no log files found — skipping exhaustion check ($ctx)"
        return 0
    fi
    local hit
    for lf in "${logs[@]}"; do
        if hit="$(grep -nE "$VMNET_EXHAUSTION_PATTERN" "$lf" 2>/dev/null)"; then
            echo "  detected in log: $lf"
            echo "$hit" | head -20
            fail "vmnet exhaustion indicator detected [$name] ($ctx): $lf"
        fi
    done
    pass "[$name] no vmnet exhaustion (1001/VMNET_FAILURE) ($ctx) — checked ${#logs[@]} log file(s)"
}

# Assert that the given cluster's Node is Ready and all CP components are Running.
assert_cluster_healthy() {
    local name="$1"
    local ctx="kanata-$name"

    kubectl --context "$ctx" cluster-info --request-timeout=10s >/dev/null 2>&1 \
        || fail "[$name] cluster-info unreachable ($ctx)"

    local ready
    ready="$(kubectl --context "$ctx" get nodes --no-headers 2>/dev/null | grep -c 'Ready' || true)"
    [ "$ready" -ge 1 ] \
        || fail "[$name] Node not Ready (Ready row count=$ready)"

    # Verify all CP static pods are Running
    local pods
    pods="$(kubectl --context "$ctx" get pods -A --no-headers 2>/dev/null || true)"
    echo "$pods" | sed 's/^/    /'
    local comp
    for comp in "${CP_COMPONENTS[@]}"; do
        # No matching pod row means the CP component has not started at all → FAIL
        if ! echo "$pods" | grep -qi -- "$comp"; then
            fail "[$name] no pod row matching CP component '$comp' (may not have started)"
        fi
        # All pod rows matching this component must be Running (derived names like kube-apiserver-... are accepted)
        if echo "$pods" | grep -i -- "$comp" | grep -qiv 'Running'; then
            # Show the non-Running rows before failing
            echo "$pods" | grep -i -- "$comp" | grep -iv 'Running' | sed 's/^/    NOT-RUNNING: /'
            fail "[$name] CP component '$comp' has pod(s) not in Running state"
        fi
    done
    pass "[$name] Node Ready + CP components Running ($ctx)"
}

# If the census spike binary is available, measure and display the remaining vmnet headroom
# (optional, diagnostic only). Pass a minimum headroom threshold as the second argument
# to also assert quantitatively (e.g., assert_vmnet_headroom 20).
VMNET_HEADROOM_MIN="${VMNET_HEADROOM_MIN:-20}"
report_vmnet_headroom() {
    local phase="$1"
    local min_headroom="${2:-}"   # empty = display only (no assertion)
    if [ -z "$CENSUS_BIN" ] || [ ! -x "$CENSUS_BIN" ]; then
        log "  (CENSUS_BIN not set) skipping headroom measurement ($phase) — no quantitative assertion"
        return 0
    fi
    log "  (optional) measuring remaining headroom via census cap ($phase)"
    # "cap" counts how many successive vmnet_network_create calls succeed before 1001 at the limit of 32.
    # Running this while 2 clusters are active yields the remaining headroom (= 32 - already consumed).
    # This serves as supporting evidence that "reservation count is cluster-order, not VM-order".
    # Note: census itself temporarily consumes headroom until CFRelease returns the reservations,
    # so only run this when there is ample margin during production cluster operation.
    # Do not run this when near exhaustion.
    local cap_output
    cap_output="$("$CENSUS_BIN" cap 2>&1)" || true
    echo "$cap_output" | tail -5 | sed 's/^/    /'
    if [ -n "$min_headroom" ]; then
        # Extract the final numeric value from cap output as the headroom
        local headroom
        headroom="$(echo "$cap_output" | grep -oE '[0-9]+' | tail -1 || echo "")"
        if [ -z "$headroom" ]; then
            log "  WARN: could not extract headroom value from census output ($phase) — skipping assertion"
        elif [ "$headroom" -lt "$min_headroom" ]; then
            fail "[$phase] vmnet headroom insufficient: headroom=$headroom < min=$min_headroom (exhaustion risk)"
        else
            pass "[$phase] vmnet headroom=$headroom >= min=$min_headroom (not exhausted)"
        fi
    fi
}

create_cluster() {
    local name="$1"
    log "  create cluster $name (BLOCK until CP ready, timeout=${CP_BOOT_TIMEOUT}s)"
    "$KANATA_BIN" create cluster "$name" --timeout "$CP_BOOT_TIMEOUT" \
        || fail "create cluster $name timed out or returned an error"
    [ -f "$CLUSTERS_ROOT/$name/cluster.json" ] \
        || fail "cluster.json not found after create cluster $name"
    grep -q "kanata-$name" "$KUBE_CONFIG" \
        || fail "context kanata-$name was not appended to ~/.kube/config"
}

delete_cluster() {
    local name="$1"
    log "  delete cluster $name --force"
    "$KANATA_BIN" delete cluster "$name" --force \
        || fail "delete cluster $name failed"
    [ ! -d "$CLUSTERS_ROOT/$name" ] \
        || fail "stateDir still exists after delete: $CLUSTERS_ROOT/$name"
}

# ---------------------------------------------------------------------------
# SIGKILL PROHIBITED: vmnet reservations are released only on graceful process exit.
# Forcibly killing a process with kill -9 / SIGKILL leaves reservations in the system
# and they cannot be reclaimed until the next reboot. This script never uses SIGKILL.
# EXIT / SIGINT / SIGTERM traps ensure "kanata delete cluster --force" (graceful) always runs.
# ---------------------------------------------------------------------------
cleanup() {
    log "Cleaning up..."
    for c in "$CLUSTER_DEV" "$CLUSTER_TEST"; do
        if [ -d "$CLUSTERS_ROOT/$c" ]; then
            log "  deleting cluster (graceful): $c"
            # --force performs a graceful shutdown + stateDir removal. Never uses SIGKILL.
            # Continue to the next cluster even on failure to minimize leaks.
            "$KANATA_BIN" delete cluster "$c" --force 2>/dev/null || true
        fi
    done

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
# Guarantee graceful cleanup on EXIT / SIGINT / SIGTERM. SIGKILL cannot be trapped,
# so always kill this script with SIGTERM (kill <pid>), never SIGKILL.
trap cleanup EXIT INT TERM

# ---------------------------------------------------------------------------
# Hardware gate
# ---------------------------------------------------------------------------
if [ "$KANATA_E2E_HARDWARE" != "1" ]; then
    echo "SKIP: e2e-m23 requires real hardware (vmnet + launchd to start 2 cluster VMs simultaneously)."
    echo "      Set KANATA_E2E_HARDWARE=1 to run."
    echo "      Example: KANATA_E2E_HARDWARE=1 bash e2e/e2e-m23-multicluster-vmnet.sh"
    exit 0
fi

# ---------------------------------------------------------------------------
# T0: Prerequisites check + stale cluster cleanup + kubeconfig backup
# ---------------------------------------------------------------------------
log "T0: prerequisites check + idempotent cleanup"

[ -x "$KANATA_BIN" ] \
    || fail "T0: kanata binary not found: $KANATA_BIN (run make build)"

command -v kubectl >/dev/null 2>&1 \
    || fail "T0: kubectl not found"

# Pre-delete stale clusters (dev/test) — a leftover from a previous run would conflict with same-name create
for c in "$CLUSTER_DEV" "$CLUSTER_TEST"; do
    if [ -d "$CLUSTERS_ROOT/$c" ]; then
        log "  removing stale cluster: $c"
        "$KANATA_BIN" delete cluster "$c" --force 2>/dev/null || rm -rf "$CLUSTERS_ROOT/$c"
    fi
done

# Truncate old logs — launchd StandardOut/Err logs are appended across runs, so leftover
# 1001/VMNET_FAILURE entries from a previous run would cause false positives in
# assert_no_vmnet_exhaustion. Clear known logs before starting.
# (Safe to truncate here since no clusters are running yet.)
for c in "$CLUSTER_DEV" "$CLUSTER_TEST"; do
    # shellcheck disable=SC2207
    old_logs=($(cluster_logs "$c" | sort -u))
    for lf in "${old_logs[@]}"; do
        : > "$lf" 2>/dev/null || true
    done
done

# Back up ~/.kube/config (restored after the test)
mkdir -p "$HOME/.kube"
KUBE_CONFIG_BACKUP="/tmp/kube-config-m23-backup-$$"
if [ -f "$KUBE_CONFIG" ]; then
    cp "$KUBE_CONFIG" "$KUBE_CONFIG_BACKUP"
    log "  backed up existing ~/.kube/config to: $KUBE_CONFIG_BACKUP"
else
    touch "$KUBE_CONFIG_BACKUP"   # empty = marker to delete after test
    log "  ~/.kube/config does not exist (will be removed after test)"
fi

report_vmnet_headroom "T0 start (0 clusters)"
pass "T0: prerequisites check complete"

# ---------------------------------------------------------------------------
# T1: Create dev cluster
# ---------------------------------------------------------------------------
log "T1: creating dev cluster"
create_cluster "$CLUSTER_DEV"
assert_cluster_healthy "$CLUSTER_DEV"
assert_no_vmnet_exhaustion "$CLUSTER_DEV" "T1 immediately after dev create"
pass "T1: dev cluster created, CP Ready"

# ---------------------------------------------------------------------------
# T2: Create test cluster (dev must remain healthy after the second cluster is created)
# ---------------------------------------------------------------------------
log "T2: creating test cluster (2nd cluster)"
create_cluster "$CLUSTER_TEST"
assert_cluster_healthy "$CLUSTER_TEST"
assert_no_vmnet_exhaustion "$CLUSTER_TEST" "T2 immediately after test create"

# Key assertion: after creating the second cluster, the first (dev) must still be alive
log "  re-verifying that dev is still healthy after the 2nd cluster was created"
assert_cluster_healthy "$CLUSTER_DEV"
assert_no_vmnet_exhaustion "$CLUSTER_DEV" "T2 re-check dev after test was created"
pass "T2: test cluster created, both clusters healthy (concurrent operation confirmed)"

# ---------------------------------------------------------------------------
# T3: Comprehensive verification of 2 clusters running concurrently
# ---------------------------------------------------------------------------
log "T3: verifying 2 clusters running concurrently"

GET_OUTPUT="$("$KANATA_BIN" get clusters)"
echo "$GET_OUTPUT"
echo "$GET_OUTPUT" | grep -q "$CLUSTER_DEV"  || fail "T3: $CLUSTER_DEV not found in get clusters"
echo "$GET_OUTPUT" | grep -q "$CLUSTER_TEST" || fail "T3: $CLUSTER_TEST not found in get clusters"

# Both contexts must coexist in kubeconfig
grep -q "kanata-$CLUSTER_DEV"  "$KUBE_CONFIG" || fail "T3: context kanata-$CLUSTER_DEV not found"
grep -q "kanata-$CLUSTER_TEST" "$KUBE_CONFIG" || fail "T3: context kanata-$CLUSTER_TEST not found"

report_vmnet_headroom "T3 (2 clusters running)" "$VMNET_HEADROOM_MIN"
pass "T3: both clusters in get clusters, both contexts present, both CPs healthy"

# ---------------------------------------------------------------------------
# T4: Confirm no vmnet exhaustion (final check with 2 clusters running)
# ---------------------------------------------------------------------------
log "T4: verifying no vmnet exhaustion (1001 / VMNET_FAILURE) in both cluster logs"
assert_no_vmnet_exhaustion "$CLUSTER_DEV"  "T4 with 2 clusters running"
assert_no_vmnet_exhaustion "$CLUSTER_TEST" "T4 with 2 clusters running"
echo "  Note: In M23 (option A) reservations are per network = per cluster. Pass CENSUS_BIN to"
echo "        measure the remaining headroom while 2 clusters are running. The cap value should"
echo "        confirm 'reservation count is cluster-order, not VM-order'"
echo "        (expect cap ~30 with 2 clusters against the limit of 32)."
pass "T4: no vmnet exhaustion in either cluster while both are running"

# ---------------------------------------------------------------------------
# T5: create → delete → create regression (no reboot / no vmnet leak)
# ---------------------------------------------------------------------------
log "T5: running create → delete → create cycle on dev (must succeed without reboot)"

delete_cluster "$CLUSTER_DEV"

# After deleting dev, test must still be healthy (one delete must not affect the other)
log "  verifying test is still healthy after dev was deleted"
assert_cluster_healthy "$CLUSTER_TEST"

# Re-create dev under the same name — passes without reboot if the reservation was released
create_cluster "$CLUSTER_DEV"
assert_cluster_healthy "$CLUSTER_DEV"
assert_no_vmnet_exhaustion "$CLUSTER_DEV" "T5 after dev re-create (no leak)"

# After re-create, test must still be healthy = concurrent operation maintained after the cycle
assert_cluster_healthy "$CLUSTER_TEST"
report_vmnet_headroom "T5 after dev re-create (2 clusters running)" "$VMNET_HEADROOM_MIN"
pass "T5a: dev create→delete→create succeeded without reboot, no vmnet leak"

# T5b: symmetric cycle on test — delete and re-create test, verify dev is not affected
log "T5b: running create → delete → create cycle on test (symmetric regression)"

delete_cluster "$CLUSTER_TEST"

# After deleting test, dev must still be healthy (one delete must not affect the other)
log "  verifying dev is still healthy after test was deleted"
assert_cluster_healthy "$CLUSTER_DEV"

# Re-create test under the same name — passes without reboot if the reservation was released
create_cluster "$CLUSTER_TEST"
assert_cluster_healthy "$CLUSTER_TEST"
assert_no_vmnet_exhaustion "$CLUSTER_TEST" "T5b after test re-create (no leak)"

# After re-create, dev must still be healthy = concurrent operation maintained after the cycle
assert_cluster_healthy "$CLUSTER_DEV"
report_vmnet_headroom "T5b after test re-create (2 clusters running)" "$VMNET_HEADROOM_MIN"
pass "T5: both dev/test cycles complete, no vmnet leak, no reboot required"

# ---------------------------------------------------------------------------
# T6: Verify cleanup (explicit delete → contexts disappear). The EXIT trap also handles cleanup.
# ---------------------------------------------------------------------------
log "T6: explicit delete → contexts must be removed from kubeconfig"

delete_cluster "$CLUSTER_DEV"
delete_cluster "$CLUSTER_TEST"

# Verify both contexts are gone.
# \b is unstable across tools/OS, so match against the kubeconfig name field boundary instead.
# Context entries in YAML have the form "  name: kanata-<name>", so verify
# that no "name: kanata-<clusterName>" line remains (with surrounding spaces/colons).
for c in "$CLUSTER_DEV" "$CLUSTER_TEST"; do
    if grep -E "(^|[[:space:]])name:[[:space:]]+kanata-${c}([[:space:]]|$)" "$KUBE_CONFIG" 2>/dev/null; then
        fail "T6: context kanata-$c was not removed from ~/.kube/config"
    fi
done
report_vmnet_headroom "T6 (after all clusters deleted — headroom should be back to T0 level)"
pass "T6: both clusters deleted, contexts removed"

# ---------------------------------------------------------------------------
# Complete
# ---------------------------------------------------------------------------
log "All tests complete"
echo ""
echo "=== RESULT: PASS ==="
