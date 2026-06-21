#!/usr/bin/env bash
# approve-csr.sh — kubelet-serving CSR approval helper
#
# usage: source e2e/approve-csr.sh
#        approve_pending_csrs [timeout_seconds]
#
# kind's controller-manager does not auto-approve Pending CSRs.
# e2e-m10 uses this helper to approve them via polling (lighter and more
# deterministic than deploying kubelet-csr-approver; approval logs are visible
# which makes false PASSes easier to detect).

# approve_pending_csrs <timeout>
#   Approve all Pending kubelet-serving CSRs within the given timeout seconds.
#   If the timeout is reached, immediately exits with code 1 (HARD FAIL).
approve_pending_csrs() {
    local timeout="${1:-120}"
    local deadline=$(( $(date +%s) + timeout ))
    local approved=0

    echo "[csr] waiting to approve Pending CSRs (timeout=${timeout}s)"
    while true; do
        # Enumerate Pending kubelet-serving CSRs
        local pending
        pending=$(kubectl get csr -o json 2>/dev/null \
            | python3 -c "
import sys, json
data = json.load(sys.stdin)
for item in data.get('items', []):
    signer = item.get('spec', {}).get('signerName', '')
    conditions = item.get('status', {}).get('conditions', [])
    types = [c.get('type','') for c in conditions]
    if signer == 'kubernetes.io/kubelet-serving' and 'Approved' not in types:
        print(item['metadata']['name'])
" 2>/dev/null)

        if [ -n "$pending" ]; then
            echo "[csr] approving Pending CSRs:"
            echo "$pending" | while read -r name; do
                echo "      kubectl certificate approve $name"
                kubectl certificate approve "$name"
            done
            approved=$(( approved + $(echo "$pending" | wc -l | tr -d ' ') ))
        fi

        # Done when at least one kubelet-serving CSR is in Approved,Issued state
        local issued
        issued=$(kubectl get csr -o json 2>/dev/null \
            | python3 -c "
import sys, json
data = json.load(sys.stdin)
count = 0
for item in data.get('items', []):
    signer = item.get('spec', {}).get('signerName', '')
    conditions = item.get('status', {}).get('conditions', [])
    types = [c.get('type','') for c in conditions]
    cert = item.get('status', {}).get('certificate', '')
    if signer == 'kubernetes.io/kubelet-serving' and 'Approved' in types and cert:
        count += 1
print(count)
" 2>/dev/null)

        if [ "${issued:-0}" -ge 1 ]; then
            echo "[csr] CSR approval and issuance complete (approved_total=${approved}, issued=${issued})"
            return 0
        fi

        if [ "$(date +%s)" -ge "$deadline" ]; then
            echo "[csr] FAIL: timeout (${timeout}s) — CSR did not reach Approved,Issued state"
            kubectl get csr 2>/dev/null || true
            exit 1
        fi

        sleep 2
    done
}

# start_csr_approver_loop <kube_context> [interval_seconds]
#   Start a background loop that continuously approves Pending CSRs.
#   Sets CSR_APPROVER_PID to the loop's PID.
#   Stop with stop_csr_approver_loop.
CSR_APPROVER_PID=""
start_csr_approver_loop() {
    local ctx="${1:-}"
    local interval="${2:-5}"

    echo "[csr] starting CSR approval loop (context=${ctx}, interval=${interval}s)"
    (
        while true; do
            pending=$(kubectl --context "$ctx" get csr -o json 2>/dev/null \
                | python3 -c "
import sys, json
data = json.load(sys.stdin)
for item in data.get('items', []):
    signer = item.get('spec', {}).get('signerName', '')
    conditions = item.get('status', {}).get('conditions', [])
    types = [c.get('type','') for c in conditions]
    if signer == 'kubernetes.io/kubelet-serving' and 'Approved' not in types:
        print(item['metadata']['name'])
" 2>/dev/null || true)
            if [ -n "$pending" ]; then
                echo "[csr-loop] approving Pending CSRs:"
                echo "$pending" | while read -r name; do
                    echo "      kubectl certificate approve $name"
                    kubectl --context "$ctx" certificate approve "$name" 2>/dev/null || true
                done
            fi
            sleep "$interval"
        done
    ) &
    CSR_APPROVER_PID=$!
    echo "[csr] CSR approval loop PID=$CSR_APPROVER_PID"
}

# stop_csr_approver_loop
#   Stop the loop started by start_csr_approver_loop.
stop_csr_approver_loop() {
    if [ -n "${CSR_APPROVER_PID:-}" ] && kill -0 "$CSR_APPROVER_PID" 2>/dev/null; then
        echo "[csr] stopping CSR approval loop (PID=$CSR_APPROVER_PID)"
        kill -TERM "$CSR_APPROVER_PID" 2>/dev/null || true
        CSR_APPROVER_PID=""
    fi
}
