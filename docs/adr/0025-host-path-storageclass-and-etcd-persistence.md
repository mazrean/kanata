# ADR-0025 — Default `standard` StorageClass, dynamic host-path PVC provisioning, and etcd persistence

- Status: Accepted (2026-06-22)
- Date: 2026-06-22
- Deciders: mazrean
- Related: ADR-0014 (static pods and self-hosted control plane)

## Context

M26 addresses two related gaps in the kanata storage story:

1. **No PVC support**: the previous design had no CSI driver and no StorageClass. PVC-backed volumes failed at mount time. Users who needed persistent storage across Pod restarts had no supported path inside the cluster.

2. **Ephemeral etcd**: etcd's data volume was an `emptyDir` equivalent inside the Pod VM. Every time the kanata service stopped — host reboot, `launchctl bootout`, crash — all Kubernetes objects were lost. launchd's `RunAtLoad` key re-launches the service on reboot, but etcd started fresh each time, making the cluster effectively stateless.

### Constraints

- **etcd is a static pod and cannot itself use a PVC**. PVC binding requires a running apiserver, controller-manager, and provisioner — all of which depend on etcd. This is the same circular bootstrap constraint faced by kubeadm and kind, both of which back etcd with a host-path volume directly in the static pod manifest.
- **All Pod VMs run on the same macOS host**. There is no network-attached storage, no multi-host coordination, and no kernel CSI driver. Any persistent backing must be a directory on the host filesystem.
- **virtiofs is the existing volume-sharing mechanism**. Volumes are already shared into Pod VMs via virtiofs (ADR-0014 Option C). The host-path PV backing dirs follow the same path, no new mechanism is needed.

### State directory layout (existing)

Each cluster already owns a state directory:

```
~/.kanata/clusters/<name>/
  io.kanata.kanata.<name>.plist   # launchd service file
  artifacts/                      # image cache, kernel binaries
  pki/                            # TLS certificates
  static-pods/                    # materialised CP manifests
```

M26 adds `storage/` under that root.

---

## Decision

### Storage root layout

A new `storage/` directory is created under each cluster's state dir on first use:

```
~/.kanata/clusters/<name>/storage/
  etcd-data/        # etcd data directory (hostPath in the etcd static pod manifest)
  pv/               # dynamic PV backing directories
    <pv-name>/      # one subdirectory per dynamically provisioned PV
```

### Default StorageClass `standard`

kanata registers a StorageClass named `standard` with the following attributes:

| Field | Value |
|---|---|
| `provisioner` | `kanata.io/host-path` |
| `reclaimPolicy` | `Delete` |
| `volumeBindingMode` | `Immediate` |
| Annotation | `storageclass.kubernetes.io/is-default-class: "true"` |

This mirrors the default StorageClass name used by kind and kubeadm-bootstrapped clusters, so workloads written for those environments work without modification.

### In-process host-path provisioner

An in-process provisioner (no external controller binary) runs inside `run-node` on the control-plane node. It:

1. Watches PVCs via the Kubernetes informer.
2. For each unbound PVC that requests the `standard` StorageClass (or no StorageClass, since `standard` is annotated default), creates a backing directory at `storage/pv/<pv-name>/`.
3. Creates a hostPath PV pre-bound to that PVC via `spec.claimRef`, with `persistentVolumeReclaimPolicy: Delete`.
4. On PVC deletion with a `Delete` reclaim policy, removes the PV object and the backing directory from the host filesystem.

The hostPath PV is shared into Pod VMs via virtiofs, the same mechanism already used for other volume types (ADR-0014 Option C). Because all node VMs run on the same macOS host, any node can mount the volume — the backing directory is reachable from all gateway VMs on the host. Effective access semantics are ReadWriteOnce-style (a single writer is expected; no POSIX locking is enforced across VMs).

### etcd persistence

The etcd static pod manifest (embedded in the kanata Resource Bundle — ADR-0014 M16 addendum) changes etcd's `--data-dir` volume from `emptyDir` to a `hostPath` pointing at the absolute path of `storage/etcd-data/`. The token `{{ETCD_DATA_DIR}}` is added to the manifest template and is substituted with the real path at materialize time.

When launchd restarts the kanata service after a host reboot (`RunAtLoad: true`), the etcd Pod VM mounts the same host directory. etcd recovers its WAL and snapshots from disk. Kubernetes objects (Deployments, Services, ConfigMaps, etc.) that existed before the reboot are restored.

**Bootstrap constraint**: etcd uses a hostPath at the static pod level. The PVC system described above is NOT involved in etcd's persistence. This mirrors the approach taken by kubeadm and kind.

**Descriptive objects for observability**: after the apiserver is up, kanata creates a PV named `etcd-data` (hostPath, `Retain` reclaim policy, pre-bound) and a PVC `etcd-data` in the `kube-system` namespace (StorageClass `standard`) shown as `Bound`. These objects are **descriptive only** — they document the backing path and make it visible via `kubectl get pv,pvc -A`. They do not drive the actual mount, which is managed at the static pod manifest level.

### Limitations (documented honestly)

| Limitation | Detail |
|---|---|
| Single-host backing | hostPath volumes are directories on the macOS host. There is no network storage, no RWX semantics across multiple physical hosts, and no replication. |
| No capacity enforcement | PV `spec.capacity.storage` is advisory. kanata does not enforce quotas or limit how much data a workload writes. |
| Delete reclaim removes data | When a PVC is deleted with the `Delete` reclaim policy, the backing directory and all its contents are permanently removed from the host. |
| No volume resizing | `allowVolumeExpansion` is not supported. The PV size is fixed at provision time. |

---

## Consequences

### Positive

- PVC-backed workloads that use the default StorageClass (e.g. StatefulSets with `volumeClaimTemplates`) work out of the box with no user configuration.
- etcd data survives host reboots. The cluster restores its previous state when the launchd service is re-launched, including Deployments, Services, and custom resources.
- The host-path provisioner requires no external binary or sidecar — it is entirely in-process, consistent with kanata's single-binary design.
- The `standard` StorageClass name matches kind and kubeadm defaults, so existing workload manifests work without modification.

### Negative

- hostPath PV data lives on the macOS host filesystem. A `kanata delete cluster` will remove the state directory and all PV backing data. There is no separate backup mechanism.
- Deleting a PVC with `Delete` reclaim policy permanently removes data. Users must back up PV data manually before deleting PVCs.
- No capacity enforcement means a runaway workload can fill the host disk without any cluster-side guardrail.
- The descriptive `etcd-data` PVC in `kube-system` is `Bound` by convention but does not represent the actual mount. Tooling that inspects PVC status to infer mount state may give a misleading result.
- `hostPath` volumes remain unsupported for user Pods (Pod spec `volumes[].hostPath`) — the restriction in `validatePodSpec` is unchanged. The provisioner allocates host-path backing dirs internally; the virtiofs delivery is transparent to the Pod spec.
