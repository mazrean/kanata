# kanata Operations Guide

Day-to-day operational procedures: viewing logs, controlling the background service, and managing the image cache.

---

## Viewing logs

Each cluster writes its own log file.

```bash
# tail in real time (cluster named dev)
tail -f /tmp/kanata-dev.log
```

| File | Content |
|---|---|
| `/tmp/kanata-<name>.log` | kanata log for cluster `<name>` |

All kanata output goes to this file.

---

## Managing the background service

kanata runs each cluster as a macOS background service managed by launchd. `kanata create cluster` registers and starts the service automatically. Use `launchctl` to control it manually.

| Action | Command |
|---|---|
| Stop | `launchctl bootout gui/$(id -u) ~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist` |
| Start | `launchctl bootstrap gui/$(id -u) ~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist` |
| Restart | Stop, then Start. |

Replace `<name>` with your cluster name.

---

## Checking service status

```bash
launchctl print gui/$(id -u)/io.kanata.kanata.<name>
```

Look at the `state` field. `running` means the process is alive. A non-zero `last exit code` indicates a crash — check the log.

---

## Image cache

The OCI image cache is stored at:

```
~/.kanata/clusters/<name>/artifacts/images/
```

There is **no automatic image garbage collection**. To free disk space, stop the cluster first, then remove unused entries under `images/` manually.

```bash
# stop the cluster before touching the cache
launchctl bootout gui/$(id -u) ~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist

# inspect cache size
du -sh ~/.kanata/clusters/<name>/artifacts/images/

# remove specific image directories as needed
rm -rf ~/.kanata/clusters/<name>/artifacts/images/<image-to-remove>
```

Image caches are per-cluster and are not shared between clusters.

---

## Pod state after a service restart

Pod VMs share the lifetime of the kanata process. When the service stops — whether via `launchctl bootout`, a host reboot, or a crash — all Pod VMs stop with it.

**etcd data is persisted.** etcd's data directory is backed by a host-path volume at `~/.kanata/clusters/<name>/storage/etcd-data/`. When launchd restarts the service, etcd reads from the same directory and restores its previous state. Kubernetes objects — Deployments, Services, ConfigMaps, Secrets, and so on — are recovered automatically.

**PVC-backed volumes are also persistent.** Data directories under `~/.kanata/clusters/<name>/storage/pv/` are not removed on service restart.

**What is lost on restart**: the running Pod VMs themselves. Once the cluster is back up, Deployments and StatefulSets reschedule their Pods automatically. Pods created directly (`kubectl run`, bare Pod objects) must be recreated manually.

**On hard resets**: deleting and recreating the cluster removes the state directory (including `storage/`) — all data is lost permanently.

```bash
kanata delete cluster dev   # removes all state
kanata create cluster dev   # fresh cluster
```

---

## Resource footprint

A running single-node cluster uses roughly **1–2 GB of RAM**, comparable to kind, minikube, and colima while running. The control plane runs as several microVMs; each running Pod adds one more. When no cluster exists, kanata uses **zero resources** — no background process runs.

---

## Related documents

- [Configuration Reference](configuration.md) — CLI flags and cluster configuration
- [Troubleshooting](troubleshooting.md) — common failures
