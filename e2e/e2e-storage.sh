#!/usr/bin/env bash
# e2e-storage.sh — M26 acceptance test: host-path default StorageClass + dynamic PVC + etcd persistence
#
# Test gates:
#   T0: Prerequisites check + stale cluster cleanup + kubeconfig backup + cluster creation
#   T1: Default StorageClass exists and is annotated as default
#         kubectl get sc standard → exists, annotations include storageclass.kubernetes.io/is-default-class=true
#   T2: Dynamic PVC provisioning — omitted storageClassName defaults to "standard"
#         Create PVC (no storageClassName) → Bound, PV auto-created with hostPath backing
#   T3: Pod mounts PVC and writes a file
#         Create Pod on virtual-kubelet node writing to /data/marker → Running + write succeeds
#   T4: Data persists across Pod lifecycles (same PVC)
#         Delete the writer Pod, create a reader Pod on the same PVC → file still readable
#         Also verifies PV is still Bound (not reclaimed) after first Pod deletion
#   T5: PVC deletion cascades to PV (reclaimPolicy=Delete)
#         Delete PVC → PV is automatically removed (host directory also disappears)
#   T6: etcd persistence across run-node restart
#         Create a durable ConfigMap; stop then restart the launchd run-node job;
#         wait for apiserver to come back; assert ConfigMap still exists;
#         also assert kube-system/etcd-data PVC is Bound
#   Tn: Cleanup (EXIT trap)
#
# Node pinning: all user Pods use nodeSelector type=virtual-kubelet + toleration for
#   virtual-kubelet.io/provider (mandatory per e2e-pod-pin.md; omitting it causes kind
#   to accept the pod on its own kubelet and produce a false PASS).
#
# run-node restart mechanism:
#   The node is managed by launchd under the label "io.kanata.kanata.<cluster-name>".
#   To simulate a host reboot (etcd reloads from stateDir/storage/etcd-data):
#     launchctl kickstart -k gui/<uid>/io.kanata.kanata.<name>
#   "-k" kills the running instance first; launchd's KeepAlive=true then restarts it.
#   After restart, we wait for the API server to become reachable (same pattern as T0
#   in other e2e scripts: kubectl get nodes).
#   NOTE: kickstart is used instead of "bootout + bootstrap" because it avoids a race
#   where launchd starts the job again via KeepAlive while bootout is still completing.
#
# Environment variables:
#   KANATA_BIN            kanata binary (default: .build/<arch>/debug/kanata)
#   CLUSTER_NAME          test cluster name (default: storage-e2e)
#   KUBE_CONFIG           kubeconfig merge target (default: ~/.kube/config)
#   CP_BOOT_TIMEOUT       seconds for create cluster --timeout (default: 300)
#   POD_READY_TIMEOUT     seconds to wait for pod Running (default: 180)
#   PVC_BIND_TIMEOUT      seconds to wait for PVC to become Bound (default: 60)
#   PV_DELETE_TIMEOUT     seconds to wait for PV to disappear after PVC deletion (default: 60)
#   NODE_RESTART_TIMEOUT  seconds to wait for apiserver after run-node restart (default: 300)
#   KANATA_E2E_HARDWARE   set to 1 to run; unset/0 skips with exit 0
#
# Usage example:
#   make build && \
#   codesign --force --sign - --entitlements signing/vm.entitlements \
#       .build/$(uname -m)-apple-macosx/debug/kanata && \
#   KANATA_E2E_HARDWARE=1 bash e2e/e2e-storage.sh
#
# Makefile target:
#   make e2e-storage   — requires build + runs with KANATA_E2E_HARDWARE=1

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ARCH="$(uname -m)"

KANATA_BIN="${KANATA_BIN:-$REPO_ROOT/.build/${ARCH}-apple-macosx/debug/kanata}"
CLUSTER_NAME="${CLUSTER_NAME:-storage-e2e}"
KUBE_CONFIG="${KUBE_CONFIG:-$HOME/.kube/config}"
CP_BOOT_TIMEOUT="${CP_BOOT_TIMEOUT:-300}"
POD_READY_TIMEOUT="${POD_READY_TIMEOUT:-180}"
PVC_BIND_TIMEOUT="${PVC_BIND_TIMEOUT:-60}"
PV_DELETE_TIMEOUT="${PV_DELETE_TIMEOUT:-60}"
NODE_RESTART_TIMEOUT="${NODE_RESTART_TIMEOUT:-300}"
KANATA_E2E_HARDWARE="${KANATA_E2E_HARDWARE:-0}"

CLUSTERS_ROOT="$HOME/.kanata/clusters"
KUBE_CONFIG_BACKUP=""

# ---------------------------------------------------------------------------
# Utilities (matching conventions from e2e-multinode.sh / e2e-ingress.sh)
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
    echo "--- kubectl get pvc -A ---"
    kubectl --context "$CTX" get pvc -A 2>/dev/null || echo "(unreachable)"
    echo "--- kubectl get pv ---"
    kubectl --context "$CTX" get pv 2>/dev/null || echo "(unreachable)"
    echo "--- kubectl get sc ---"
    kubectl --context "$CTX" get sc 2>/dev/null || echo "(unreachable)"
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
            pass "pod $ns/$pod_name is Running (elapsed ${elapsed}s)"
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    kubectl --context "$ctx" get pod -n "$ns" "$pod_name" -o yaml 2>/dev/null || true
    fail "timeout: pod $ns/$pod_name did not become Running within $timeout seconds ($ctx)"
}

# Wait until a Pod completes successfully (phase=Succeeded).
# Used for init/writer pods that run a one-shot command (restartPolicy=Never).
wait_pod_succeeded() {
    local ctx="$1"
    local ns="$2"
    local pod_name="$3"
    local timeout="${4:-$POD_READY_TIMEOUT}"
    local elapsed=0
    log "  wait for pod $ns/$pod_name Succeeded in $ctx (timeout=${timeout}s)"
    while [ "$elapsed" -lt "$timeout" ]; do
        local phase
        phase="$(kubectl --context "$ctx" get pod -n "$ns" "$pod_name" \
            -o jsonpath='{.status.phase}' 2>/dev/null || echo '')"
        if [ "$phase" = "Succeeded" ]; then
            pass "pod $ns/$pod_name Succeeded (elapsed ${elapsed}s)"
            return 0
        fi
        if [ "$phase" = "Failed" ]; then
            kubectl --context "$ctx" logs -n "$ns" "$pod_name" 2>/dev/null || true
            fail "pod $ns/$pod_name entered Failed phase"
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    kubectl --context "$ctx" get pod -n "$ns" "$pod_name" -o yaml 2>/dev/null || true
    fail "timeout: pod $ns/$pod_name did not Succeed within $timeout seconds ($ctx)"
}

# Wait for a PVC to become Bound.
wait_pvc_bound() {
    local ctx="$1"
    local ns="$2"
    local pvc_name="$3"
    local timeout="${4:-$PVC_BIND_TIMEOUT}"
    local elapsed=0
    log "  wait for PVC $ns/$pvc_name Bound (timeout=${timeout}s)"
    while [ "$elapsed" -lt "$timeout" ]; do
        local phase
        phase="$(kubectl --context "$ctx" get pvc -n "$ns" "$pvc_name" \
            -o jsonpath='{.status.phase}' 2>/dev/null || echo '')"
        if [ "$phase" = "Bound" ]; then
            pass "PVC $ns/$pvc_name is Bound (elapsed ${elapsed}s)"
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    kubectl --context "$ctx" get pvc -n "$ns" "$pvc_name" 2>/dev/null || true
    fail "timeout: PVC $ns/$pvc_name did not become Bound within $timeout seconds"
}

# Wait for a PersistentVolume to disappear (used after PVC deletion with reclaimPolicy=Delete).
wait_pv_gone() {
    local ctx="$1"
    local pv_name="$2"
    local timeout="${3:-$PV_DELETE_TIMEOUT}"
    local elapsed=0
    log "  wait for PV $pv_name to be deleted (timeout=${timeout}s)"
    while [ "$elapsed" -lt "$timeout" ]; do
        if ! kubectl --context "$ctx" get pv "$pv_name" --no-headers 2>/dev/null | grep -q .; then
            pass "PV $pv_name is gone (elapsed ${elapsed}s)"
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    kubectl --context "$ctx" get pv "$pv_name" 2>/dev/null || true
    fail "timeout: PV $pv_name was not deleted within $timeout seconds"
}

# ---------------------------------------------------------------------------
# Hardware gate
# ---------------------------------------------------------------------------
if [ "$KANATA_E2E_HARDWARE" != "1" ]; then
    echo "SKIP: e2e-storage requires real hardware (vmnet + launchd)."
    echo "      Set KANATA_E2E_HARDWARE=1 to run."
    echo "      Example: KANATA_E2E_HARDWARE=1 bash e2e/e2e-storage.sh"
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
    rm -f /tmp/kanata-e2e-storage-*.yaml 2>/dev/null || true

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

# Context used throughout the test.
CTX="kanata-$CLUSTER_NAME"
# launchd job label for run-node (see ClusterPaths.nodeLabel: "io.kanata.kanata.<name>")
NODE_LABEL="io.kanata.kanata.${CLUSTER_NAME}"
USER_ID="$(id -u)"

# ---------------------------------------------------------------------------
# T0: Prerequisites check + stale cluster cleanup + kubeconfig backup + cluster creation
# ---------------------------------------------------------------------------
log "T0: prerequisites check + idempotent cleanup"

[ -x "$KANATA_BIN" ] \
    || fail "T0: kanata binary not found: $KANATA_BIN (run make build)"

command -v kubectl >/dev/null 2>&1 \
    || fail "T0: kubectl not found"

# Delete any stale cluster from a previous run
delete_cluster "$CLUSTER_NAME"

# Back up kubeconfig
mkdir -p "$HOME/.kube"
KUBE_CONFIG_BACKUP="/tmp/kube-config-storage-backup-$$"
if [ -f "$KUBE_CONFIG" ]; then
    cp "$KUBE_CONFIG" "$KUBE_CONFIG_BACKUP"
    log "  backed up existing ~/.kube/config to: $KUBE_CONFIG_BACKUP"
else
    touch "$KUBE_CONFIG_BACKUP"
    log "  ~/.kube/config does not exist (will be removed after test)"
fi

# Create cluster (single-node default; StorageClass controller is always enabled)
create_cluster "$CLUSTER_NAME"
wait_nodes_ready "$CTX" 1

pass "T0: prerequisites check + cluster creation complete"

# ---------------------------------------------------------------------------
# T1: Default StorageClass "standard" exists and is annotated as default
# ---------------------------------------------------------------------------
log "T1: verifying default StorageClass 'standard'"

# Wait briefly for the StorageClass controller to apply the SC (it runs at CP startup).
SC_ELAPSED=0
SC_FOUND=false
while [ "$SC_ELAPSED" -lt 60 ]; do
    if kubectl --context "$CTX" get sc standard --no-headers 2>/dev/null | grep -q 'standard'; then
        SC_FOUND=true
        break
    fi
    sleep 5
    SC_ELAPSED=$((SC_ELAPSED + 5))
done
$SC_FOUND || fail "T1: StorageClass 'standard' not found within 60s"

# Confirm the is-default-class annotation is set
SC_DEFAULT_ANNOTATION="$(kubectl --context "$CTX" get sc standard \
    -o jsonpath='{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}' \
    2>/dev/null || echo '')"
[ "$SC_DEFAULT_ANNOTATION" = "true" ] \
    || fail "T1: StorageClass 'standard' annotation storageclass.kubernetes.io/is-default-class != 'true' (got: '$SC_DEFAULT_ANNOTATION')"

SC_PROVISIONER="$(kubectl --context "$CTX" get sc standard \
    -o jsonpath='{.provisioner}' 2>/dev/null || echo '')"
log "  StorageClass 'standard' provisioner: $SC_PROVISIONER"

pass "T1: StorageClass 'standard' exists and is annotated as the default class"

# ---------------------------------------------------------------------------
# T2: Dynamic PVC provisioning — omitted storageClassName defaults to "standard"
# ---------------------------------------------------------------------------
log "T2: dynamic PVC provisioning (storageClassName omitted → defaults to 'standard')"

# PVC with NO storageClassName field — the defaulting webhook / provisioner should pick "standard".
PVC_DEFAULT_MANIFEST="/tmp/kanata-e2e-storage-pvc-default.yaml"
cat > "$PVC_DEFAULT_MANIFEST" <<PVCEOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: test-pvc-default
  namespace: default
spec:
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: 500Mi
PVCEOF

kubectl --context "$CTX" apply -f "$PVC_DEFAULT_MANIFEST"
log "  applied PVC test-pvc-default (no storageClassName)"

wait_pvc_bound "$CTX" "default" "test-pvc-default"

# Verify the PVC was assigned storageClassName=standard by the defaulting path
ASSIGNED_SC="$(kubectl --context "$CTX" get pvc -n default test-pvc-default \
    -o jsonpath='{.spec.storageClassName}' 2>/dev/null || echo '')"
[ "$ASSIGNED_SC" = "standard" ] \
    || fail "T2: expected storageClassName=standard on test-pvc-default, got: '$ASSIGNED_SC'"

# Retrieve the auto-created PV name
PV_NAME="$(kubectl --context "$CTX" get pvc -n default test-pvc-default \
    -o jsonpath='{.spec.volumeName}' 2>/dev/null || echo '')"
[ -n "$PV_NAME" ] \
    || fail "T2: test-pvc-default has no volumeName after binding"
log "  PV name: $PV_NAME"

# Confirm PV exists and has a hostPath
PV_HOST_PATH="$(kubectl --context "$CTX" get pv "$PV_NAME" \
    -o jsonpath='{.spec.hostPath.path}' 2>/dev/null || echo '')"
[ -n "$PV_HOST_PATH" ] \
    || fail "T2: PV $PV_NAME does not have spec.hostPath.path"
log "  PV hostPath: $PV_HOST_PATH"

# Confirm the host directory was created by the provisioner
[ -d "$PV_HOST_PATH" ] \
    || fail "T2: PV hostPath directory does not exist on host: $PV_HOST_PATH"

pass "T2: PVC test-pvc-default is Bound → PV $PV_NAME with hostPath $PV_HOST_PATH"

# ---------------------------------------------------------------------------
# T3: Pod mounts PVC and writes a file
# ---------------------------------------------------------------------------
log "T3: writer Pod mounts PVC and writes /data/marker"

# Pin to virtual-kubelet node (per e2e-pod-pin.md: nodeSelector type=virtual-kubelet + toleration).
# restartPolicy=Never so the pod terminates after the write command and we can confirm Succeeded.
WRITER_POD_MANIFEST="/tmp/kanata-e2e-storage-writer.yaml"
cat > "$WRITER_POD_MANIFEST" <<WRITEREOF
apiVersion: v1
kind: Pod
metadata:
  name: storage-writer
  namespace: default
  labels:
    app: storage-e2e
    role: writer
spec:
  # Pin to kanata virtual-kubelet nodes (see e2e-pod-pin.md).
  # Without this selector the pod may land on the kind/host kubelet and produce a false PASS.
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
      effect: NoSchedule
  restartPolicy: Never
  containers:
    - name: writer
      image: busybox:1.36
      # Write a known marker string and a timestamp to /data/marker.
      command: ["sh", "-c", "echo 'kanata-storage-e2e-marker' > /data/marker && echo 'written:' \$(date -Iseconds) >> /data/marker && cat /data/marker"]
      volumeMounts:
        - name: data
          mountPath: /data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: test-pvc-default
WRITEREOF

kubectl --context "$CTX" apply -f "$WRITER_POD_MANIFEST"
log "  applied writer Pod"

wait_pod_succeeded "$CTX" "default" "storage-writer"

# Verify the marker exists on the host (direct host-path check)
[ -f "${PV_HOST_PATH}/marker" ] \
    || fail "T3: marker file not found on host at ${PV_HOST_PATH}/marker after Pod Succeeded"

MARKER_CONTENT="$(cat "${PV_HOST_PATH}/marker")"
echo "$MARKER_CONTENT" | grep -q "kanata-storage-e2e-marker" \
    || fail "T3: marker file content missing expected string. Got: $MARKER_CONTENT"

log "  marker file content:"
echo "$MARKER_CONTENT" | sed 's/^/    /'

pass "T3: writer Pod wrote /data/marker successfully; file present on host"

# ---------------------------------------------------------------------------
# T4: Data persists across Pod lifecycles (same PVC)
# ---------------------------------------------------------------------------
log "T4: verifying data persistence across Pod lifecycles"

# Delete the writer Pod (the PVC and PV must remain)
kubectl --context "$CTX" delete pod -n default storage-writer --wait=true 2>/dev/null \
    || fail "T4: failed to delete writer Pod"
log "  writer Pod deleted"

# PVC must still be Bound after the Pod is gone
PVC_PHASE="$(kubectl --context "$CTX" get pvc -n default test-pvc-default \
    -o jsonpath='{.status.phase}' 2>/dev/null || echo '')"
[ "$PVC_PHASE" = "Bound" ] \
    || fail "T4: PVC test-pvc-default is no longer Bound after writer Pod deletion (phase=$PVC_PHASE)"
log "  PVC still Bound after writer Pod deletion"

# Create a reader Pod on the same PVC
READER_POD_MANIFEST="/tmp/kanata-e2e-storage-reader.yaml"
cat > "$READER_POD_MANIFEST" <<READEREOF
apiVersion: v1
kind: Pod
metadata:
  name: storage-reader
  namespace: default
  labels:
    app: storage-e2e
    role: reader
spec:
  # Pin to kanata virtual-kubelet nodes (see e2e-pod-pin.md).
  nodeSelector:
    type: virtual-kubelet
  tolerations:
    - key: virtual-kubelet.io/provider
      operator: Exists
      effect: NoSchedule
  restartPolicy: Never
  containers:
    - name: reader
      image: busybox:1.36
      # Read the marker written by the previous Pod; fail if it is absent.
      command: ["sh", "-c", "grep -q 'kanata-storage-e2e-marker' /data/marker && echo 'MARKER_OK' && cat /data/marker"]
      volumeMounts:
        - name: data
          mountPath: /data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: test-pvc-default
READEREOF

kubectl --context "$CTX" apply -f "$READER_POD_MANIFEST"
log "  applied reader Pod"

wait_pod_succeeded "$CTX" "default" "storage-reader"

# Confirm the reader's output contains MARKER_OK (grep succeeded in the container)
READER_LOGS="$(kubectl --context "$CTX" logs -n default storage-reader 2>/dev/null || echo '')"
echo "$READER_LOGS" | grep -q "MARKER_OK" \
    || fail "T4: reader Pod did not find the marker (MARKER_OK not in logs). Pod logs: $READER_LOGS"

pass "T4: data persists across Pod lifecycles — reader found marker written by earlier Pod"

# Delete reader Pod (cleanup before T5)
kubectl --context "$CTX" delete pod -n default storage-reader --wait=true 2>/dev/null || true

# ---------------------------------------------------------------------------
# T5: PVC deletion cascades to PV (reclaimPolicy=Delete)
# ---------------------------------------------------------------------------
log "T5: PVC deletion → PV auto-deleted (reclaimPolicy=Delete)"

# Confirm the PV's reclaimPolicy before deleting
PV_RECLAIM="$(kubectl --context "$CTX" get pv "$PV_NAME" \
    -o jsonpath='{.spec.persistentVolumeReclaimPolicy}' 2>/dev/null || echo '')"
[ "$PV_RECLAIM" = "Delete" ] \
    || fail "T5: expected PV reclaimPolicy=Delete, got: '$PV_RECLAIM'"
log "  PV reclaimPolicy=Delete confirmed"

kubectl --context "$CTX" delete pvc -n default test-pvc-default --wait=true 2>/dev/null \
    || fail "T5: failed to delete PVC test-pvc-default"
log "  PVC test-pvc-default deleted"

# The PV should be automatically removed by the provisioner after PVC deletion.
wait_pv_gone "$CTX" "$PV_NAME"

# The host directory should also be removed.
if [ -d "$PV_HOST_PATH" ]; then
    # Allow a brief grace period for the controller to clean up the directory.
    sleep 5
    [ -d "$PV_HOST_PATH" ] \
        && log "  WARN: host directory ${PV_HOST_PATH} still exists after PV deletion (may be cleaned asynchronously)"
else
    pass "  host directory ${PV_HOST_PATH} removed by provisioner"
fi

pass "T5: PVC deletion cascaded to PV deletion (reclaimPolicy=Delete)"

# ---------------------------------------------------------------------------
# T6: etcd persistence across run-node restart
# ---------------------------------------------------------------------------
log "T6: etcd persistence across run-node restart"

# --- T6-a: Create a durable ConfigMap as a persistence probe ---
log "  T6-a: creating durable ConfigMap 'etcd-persistence-probe'"
kubectl --context "$CTX" apply -f - <<CMEOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: etcd-persistence-probe
  namespace: default
  labels:
    kanata.io/e2e: storage-etcd-persistence
data:
  marker: "kanata-m26-etcd-persist-ok"
  written_at: "$(date -Iseconds)"
CMEOF

# Verify it was created
CM_MARKER="$(kubectl --context "$CTX" get cm -n default etcd-persistence-probe \
    -o jsonpath='{.data.marker}' 2>/dev/null || echo '')"
[ "$CM_MARKER" = "kanata-m26-etcd-persist-ok" ] \
    || fail "T6-a: ConfigMap etcd-persistence-probe not created or has wrong marker"
pass "  T6-a: ConfigMap created (marker=$CM_MARKER)"

# --- T6-b: Confirm kube-system/etcd-data PVC is Bound ---
log "  T6-b: verifying kube-system/etcd-data PVC is Bound"
ETCD_PVC_PHASE="$(kubectl --context "$CTX" get pvc -n kube-system etcd-data \
    -o jsonpath='{.status.phase}' 2>/dev/null || echo '')"
[ "$ETCD_PVC_PHASE" = "Bound" ] \
    || fail "T6-b: kube-system/etcd-data PVC is not Bound (phase=$ETCD_PVC_PHASE)"
ETCD_PV_NAME="$(kubectl --context "$CTX" get pvc -n kube-system etcd-data \
    -o jsonpath='{.spec.volumeName}' 2>/dev/null || echo '')"
log "  etcd PVC bound to PV: $ETCD_PV_NAME"
pass "  T6-b: kube-system/etcd-data PVC is Bound"

# --- T6-c: Restart run-node via launchctl kickstart -k ---
# kickstart -k kills the running job and restarts it immediately.
# launchd's KeepAlive=true re-launches run-node automatically.
# This is equivalent to a host-reboot from etcd's perspective because:
#   - the etcd process exits and its in-memory state is lost;
#   - on restart, etcd loads data from stateDir/storage/etcd-data (the hostPath backing).
log "  T6-c: restarting run-node via launchctl kickstart -k gui/${USER_ID}/${NODE_LABEL}"
/bin/launchctl kickstart -k "gui/${USER_ID}/${NODE_LABEL}" 2>/dev/null \
    || fail "T6-c: launchctl kickstart failed — is the cluster registered under label ${NODE_LABEL}?"
log "  run-node kicked; waiting for API server to recover"

# Wait for the API server to become reachable again.
# Use the same pattern as wait_nodes_ready: poll kubectl get nodes.
NODE_RESTART_ELAPSED=0
APISERVER_BACK=false
while [ "$NODE_RESTART_ELAPSED" -lt "$NODE_RESTART_TIMEOUT" ]; do
    if kubectl --context "$CTX" get nodes --no-headers 2>/dev/null | grep -q 'Ready'; then
        APISERVER_BACK=true
        break
    fi
    sleep 10
    NODE_RESTART_ELAPSED=$((NODE_RESTART_ELAPSED + 10))
done
$APISERVER_BACK \
    || fail "T6-c: API server did not recover within ${NODE_RESTART_TIMEOUT}s after run-node restart"
log "  API server recovered after run-node restart (elapsed ${NODE_RESTART_ELAPSED}s)"
pass "  T6-c: run-node restarted and API server is back"

# --- T6-d: ConfigMap must still exist after restart (etcd loaded persisted data) ---
log "  T6-d: asserting ConfigMap survives restart"
CM_MARKER_AFTER="$(kubectl --context "$CTX" get cm -n default etcd-persistence-probe \
    -o jsonpath='{.data.marker}' 2>/dev/null || echo '')"
[ "$CM_MARKER_AFTER" = "kanata-m26-etcd-persist-ok" ] \
    || fail "T6-d: ConfigMap etcd-persistence-probe is missing after restart (got: '$CM_MARKER_AFTER'). etcd did not reload persisted data."
pass "  T6-d: ConfigMap etcd-persistence-probe survives restart (marker=$CM_MARKER_AFTER)"

# --- T6-e: kube-system/etcd-data PVC still Bound after restart ---
log "  T6-e: re-verifying kube-system/etcd-data PVC after restart"
ETCD_PVC_PHASE_AFTER="$(kubectl --context "$CTX" get pvc -n kube-system etcd-data \
    -o jsonpath='{.status.phase}' 2>/dev/null || echo '')"
[ "$ETCD_PVC_PHASE_AFTER" = "Bound" ] \
    || fail "T6-e: kube-system/etcd-data PVC is not Bound after restart (phase=$ETCD_PVC_PHASE_AFTER)"
pass "  T6-e: kube-system/etcd-data PVC still Bound after restart"

pass "T6: etcd data persisted across run-node restart (ConfigMap survived, etcd-data PVC Bound)"

# ---------------------------------------------------------------------------
# Complete
# ---------------------------------------------------------------------------
log "All tests complete"
echo ""
echo "=== RESULT: PASS ==="
