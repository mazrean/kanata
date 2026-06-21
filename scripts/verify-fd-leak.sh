#!/usr/bin/env bash
# verify-fd-leak.sh — Verify APIServerProxy fd leak fix + gate correctness
#
# Usage:
#   ./scripts/verify-fd-leak.sh [--restart]
#
# With --restart: deletes and recreates the "qa" cluster before the test
#                 using the newly built binary.
# Without:        assumes cluster is already running with the new binary.
#
# PASS criteria (ALL must hold):
#   1. fd count stays bounded/flat over 200 sequential read+write cycles
#   2. No connection resets during 10-client concurrent burst
#   3. Cluster responds to both `get ns` AND `create configmap` at the end
#
# FAIL = fd growth > 200 OR any "connection reset" on concurrent burst OR cluster unresponsive

set -euo pipefail

KANATA=".build/arm64-apple-macosx/debug/kanata"
CONTEXT="kanata-qa"
CYCLES=200        # sequential create+delete configmap cycles
SAMPLE_EVERY=50
BURST_CLIENTS=10  # concurrent kubectl writers

restart_cluster=false
if [[ "${1:-}" == "--restart" ]]; then
    restart_cluster=true
fi

# ---- optional cluster restart ----
if $restart_cluster; then
    echo "==> Restarting cluster qa with new binary..."
    "$KANATA" delete cluster qa --force 2>/dev/null || true
    sleep 2
    "$KANATA" create cluster qa --timeout 300
    echo "==> Cluster qa created. Waiting 5s for apiserver to stabilize..."
    sleep 5
fi

# ---- find kanata cluster process pid ----
find_pid() {
    pgrep -f "kanata.*run-node.*qa" 2>/dev/null | head -1 \
        || lsof -ti TCP:6443 2>/dev/null | head -1 \
        || true
}

QA_PID=$(find_pid)
if [[ -z "$QA_PID" ]]; then
    echo "ERROR: could not find kanata-qa process. Is the cluster running?" >&2
    exit 1
fi
echo "==> kanata-qa pid: $QA_PID"

# ---- verify cluster is responsive before starting ----
echo "==> Pre-flight: kubectl get ns..."
if ! kubectl --context "$CONTEXT" get ns --request-timeout=10s > /dev/null 2>&1; then
    echo "ERROR: cluster not responsive before test" >&2
    exit 1
fi
echo "    OK"

# ---- helper: count fds ----
count_fds() {
    lsof -p "$1" 2>/dev/null | wc -l | tr -d ' '
}

# ---- baseline ----
baseline=$(count_fds "$QA_PID")
echo "==> Baseline fd count: $baseline"

# ---- Phase 1: sequential create+delete configmap cycles (writes) ----
echo ""
echo "==> Phase 1: $CYCLES sequential create+delete ConfigMap cycles..."
write_errors=0
declare -a fd_samples=()
fd_samples+=("$baseline")

for i in $(seq 1 $CYCLES); do
    # Create
    if ! kubectl --context "$CONTEXT" create configmap "verify-$i" \
            --from-literal=k=v --request-timeout=10s > /dev/null 2>&1; then
        echo "    WRITE ERROR: create configmap verify-$i failed at cycle $i"
        write_errors=$((write_errors + 1))
    else
        # Delete (ignore error — we only count create failures)
        kubectl --context "$CONTEXT" delete configmap "verify-$i" \
            --request-timeout=10s > /dev/null 2>&1 || true
    fi

    if (( i % SAMPLE_EVERY == 0 )); then
        fd=$(count_fds "$QA_PID")
        fd_samples+=("$fd")
        echo "    After $i cycles: $fd fds open  (write errors so far: $write_errors)"
    fi
done

after_phase1=$(count_fds "$QA_PID")
fd_samples+=("$after_phase1")
echo "==> Phase 1 complete. fd=$after_phase1, write_errors=$write_errors"

# ---- Phase 2: concurrent burst (10 parallel writers) ----
echo ""
echo "==> Phase 2: $BURST_CLIENTS concurrent create+delete writers..."
burst_errors=0
tmpdir=$(mktemp -d)
trap "rm -rf $tmpdir" EXIT

for j in $(seq 1 $BURST_CLIENTS); do
    (
        for k in $(seq 1 5); do
            name="burst-$j-$k"
            if ! kubectl --context "$CONTEXT" create configmap "$name" \
                    --from-literal=j="$j" --request-timeout=10s > /dev/null 2>&1; then
                echo "BURST_ERROR:$name" >> "$tmpdir/errors"
            else
                kubectl --context "$CONTEXT" delete configmap "$name" \
                    --request-timeout=10s > /dev/null 2>&1 || true
            fi
        done
    ) &
done
wait

burst_error_count=$(wc -l < "$tmpdir/errors" 2>/dev/null || echo 0)
burst_error_count=$(echo "$burst_error_count" | tr -d ' ')
after_burst=$(count_fds "$QA_PID")
fd_samples+=("$after_burst")
echo "==> Phase 2 complete. fd=$after_burst, burst_errors=$burst_error_count"

# ---- Phase 3: final responsiveness check ----
echo ""
echo "==> Phase 3: final cluster responsiveness..."
get_ok=false
create_ok=false

if kubectl --context "$CONTEXT" get ns --request-timeout=10s > /dev/null 2>&1; then
    echo "    get ns: OK"
    get_ok=true
else
    echo "    get ns: FAIL"
fi

if kubectl --context "$CONTEXT" create configmap verify-final \
        --from-literal=final=true --request-timeout=10s > /dev/null 2>&1; then
    echo "    create configmap: OK"
    create_ok=true
    kubectl --context "$CONTEXT" delete configmap verify-final \
        --request-timeout=10s > /dev/null 2>&1 || true
else
    echo "    create configmap: FAIL"
fi

# ---- Summary ----
final_fd=$(count_fds "$QA_PID")
fd_growth=$(( final_fd - baseline ))

echo ""
echo "==> fd count timeline:"
echo "    baseline: $baseline"
idx=0
for s in "${fd_samples[@]}"; do
    echo "    sample[$idx]: $s"
    idx=$((idx + 1))
done
echo "    final:    $final_fd  (growth=$fd_growth)"

echo ""
echo "==> Result summary:"
echo "    fd growth:         $fd_growth (threshold: ≤200)"
echo "    write errors:      $write_errors (threshold: 0)"
echo "    burst errors:      $burst_error_count (threshold: 0)"
echo "    get ns responsive: $get_ok"
echo "    write responsive:  $create_ok"

# ---- PASS/FAIL ----
MAX_FD_GROWTH=200
failed=false

if (( fd_growth > MAX_FD_GROWTH )); then
    echo "FAIL: fd growth $fd_growth > $MAX_FD_GROWTH — leak still present"
    failed=true
fi
if (( write_errors > 0 )); then
    echo "FAIL: $write_errors write errors in sequential phase"
    failed=true
fi
if (( burst_error_count > 0 )); then
    echo "FAIL: $burst_error_count errors during concurrent burst"
    failed=true
fi
if ! $get_ok; then
    echo "FAIL: cluster unresponsive to reads at end"
    failed=true
fi
if ! $create_ok; then
    echo "FAIL: cluster unresponsive to writes at end"
    failed=true
fi

if $failed; then
    exit 1
else
    echo "PASS: fd bounded (growth=$fd_growth), 0 write errors, 0 burst errors, cluster responsive (reads+writes)"
    exit 0
fi
