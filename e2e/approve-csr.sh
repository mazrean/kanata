#!/usr/bin/env bash
# approve-csr.sh — kubelet-serving CSR 承認ヘルパー
#
# usage: source e2e/approve-csr.sh
#        approve_pending_csrs [timeout_seconds]
#
# kind の controller-manager は Pending CSR を自動承認しない。
# e2e-m10 はこのヘルパーでポーリング approve する(kubelet-csr-approver デプロイより
# 軽量・確定的で、承認ログが目視できるため偽 PASS を検出しやすい)。

# approve_pending_csrs <timeout>
#   Pending な kubelet-serving CSR を timeout 秒以内にすべて approve する。
#   タイムアウトした場合は即 exit 1(HARD FAIL)。
approve_pending_csrs() {
    local timeout="${1:-120}"
    local deadline=$(( $(date +%s) + timeout ))
    local approved=0

    echo "[csr] Pending CSR の承認を待機 (timeout=${timeout}s)"
    while true; do
        # Pending な kubelet-serving CSR を列挙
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
            echo "[csr] Pending CSR を approve:"
            echo "$pending" | while read -r name; do
                echo "      kubectl certificate approve $name"
                kubectl certificate approve "$name"
            done
            approved=$(( approved + $(echo "$pending" | wc -l | tr -d ' ') ))
        fi

        # Approved,Issued な kubelet-serving CSR が 1 件以上あれば完了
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
            echo "[csr] CSR 承認・発行完了 (approved_total=${approved}, issued=${issued})"
            return 0
        fi

        if [ "$(date +%s)" -ge "$deadline" ]; then
            echo "[csr] FAIL: timeout (${timeout}s) — CSR が Approved,Issued にならなかった"
            kubectl get csr 2>/dev/null || true
            exit 1
        fi

        sleep 2
    done
}

# start_csr_approver_loop <kube_context> [interval_seconds]
#   バックグラウンドで Pending CSR を承認し続けるループを起動する。
#   PID を CSR_APPROVER_PID に設定する。
#   stop_csr_approver_loop で停止する。
CSR_APPROVER_PID=""
start_csr_approver_loop() {
    local ctx="${1:-}"
    local interval="${2:-5}"

    echo "[csr] CSR 承認ループ起動 (context=${ctx}, interval=${interval}s)"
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
                echo "[csr-loop] Pending CSR を approve:"
                echo "$pending" | while read -r name; do
                    echo "      kubectl certificate approve $name"
                    kubectl --context "$ctx" certificate approve "$name" 2>/dev/null || true
                done
            fi
            sleep "$interval"
        done
    ) &
    CSR_APPROVER_PID=$!
    echo "[csr] CSR 承認ループ PID=$CSR_APPROVER_PID"
}

# stop_csr_approver_loop
#   start_csr_approver_loop で起動したループを停止する。
stop_csr_approver_loop() {
    if [ -n "${CSR_APPROVER_PID:-}" ] && kill -0 "$CSR_APPROVER_PID" 2>/dev/null; then
        echo "[csr] CSR 承認ループ停止 (PID=$CSR_APPROVER_PID)"
        kill -TERM "$CSR_APPROVER_PID" 2>/dev/null || true
        CSR_APPROVER_PID=""
    fi
}
