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

The log level is `debug` in development builds and `info` in release (Homebrew) builds. All kanata output goes to this file.

---

## Managing the background service

kanata runs each cluster as a macOS background service managed by launchd. `kanata create cluster` registers and starts the service automatically — you do not need to run `launchctl bootstrap` yourself after creating a cluster. The commands below let you stop, start, or re-register the service manually.

`gui/$(id -u)` refers to the GUI domain of the current login user — this is why these commands do not require `sudo`.

**There are no `kanata start` / `kanata stop` subcommands.** `launchctl` is the supported way to control a running cluster because launchd manages the full service lifecycle: it restarts the cluster automatically on reboot (`RunAtLoad: true`) and handles crash recovery without extra tooling.

The launchd plist lives at `~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist`. Set a shell variable once per session to avoid repeating the path:

```bash
# set once per shell session (replace dev with your cluster name)
KANATA_PLIST=~/.kanata/clusters/dev/io.kanata.kanata.dev.plist
```

### Stop

```bash
launchctl bootout gui/$(id -u) "$KANATA_PLIST"
```

### Start (re-register after a manual bootout)

Manual `bootstrap` is only needed if you have stopped the service with `bootout` and want to start it again without deleting and recreating the cluster.

```bash
launchctl bootstrap gui/$(id -u) "$KANATA_PLIST"
```

### Restart

```bash
launchctl bootout gui/$(id -u) "$KANATA_PLIST"
launchctl bootstrap gui/$(id -u) "$KANATA_PLIST"
```

---

## Checking service status

```bash
launchctl print gui/$(id -u)/io.kanata.kanata.dev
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
launchctl bootout gui/$(id -u) "$KANATA_PLIST"

# inspect cache size
du -sh ~/.kanata/clusters/dev/artifacts/images/

# remove specific image directories as needed
rm -rf ~/.kanata/clusters/dev/artifacts/images/<image-to-remove>
```

---

## Pod state after a service restart

Pod VMs share the lifetime of the kanata process. When the kanata service stops — whether via `launchctl bootout`, a host reboot, or a crash — all Pod VMs stop with it, including the control-plane VMs (apiserver, etcd, scheduler, controller-manager, CoreDNS).

**etcd data is persisted across restarts.** etcd's data directory is backed by a host-path volume at `~/.kanata/clusters/<name>/storage/etcd-data/`. When launchd restarts the kanata service (automatically on reboot via `RunAtLoad: true`, or manually via `launchctl bootstrap`), etcd reads from the same directory and restores its previous state. Kubernetes objects that existed before the restart — Deployments, Services, ConfigMaps, Secrets, and so on — are recovered automatically.

PVC-backed volumes are also persistent. The data directories under `~/.kanata/clusters/<name>/storage/pv/` are not removed on service restart; Pods that mount PVCs will find their data intact after the cluster comes back up.

**What is lost on restart**: the running Pod VMs themselves are stopped and must be recreated by the respective controllers. Once the cluster is back up, Deployments and StatefulSets reschedule their Pods automatically. Pods that were created directly (`kubectl run`, bare Pod objects) must be recreated manually.

**On hard resets**: if you delete and recreate the cluster with `kanata delete cluster` followed by `kanata create cluster`, the state directory (including `storage/`) is removed and all data is lost permanently.

---

## Resource footprint

A single-node cluster at idle uses roughly **0.5–0.7 GB of RAM** (varies with uptime and workload). The control plane runs as 5 microVMs; each additional worker node adds one gateway microVM (~20 MB); each running Pod adds one more microVM. The control-plane microVMs run continuously and use a few percent of CPU at idle for normal Kubernetes housekeeping; gateway and idle-Pod microVMs sit near 0% until they handle traffic.

---

## Related documents

- [Configuration Reference](configuration.md) — CLI flags and cluster configuration
- [Troubleshooting](troubleshooting.md) — common failures and FAQ
