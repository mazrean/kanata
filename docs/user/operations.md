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

The log level is fixed at `debug`. All kanata output goes to this file.

---

## Managing the background service

kanata runs each cluster as a macOS background service managed by launchd. `kanata create cluster` registers and starts the service automatically — you do not need to run `launchctl bootstrap` yourself after creating a cluster. The commands below let you stop, start, or re-register the service manually. There are no `kanata start` / `kanata stop` subcommands; `launchctl` is the supported way to control a running cluster.

The launchd service identifier is `io.kanata.kanata.<name>`, and the plist lives at:

```
~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist
```

### Stop

```bash
launchctl bootout gui/$(id -u) \
  ~/.kanata/clusters/dev/io.kanata.kanata.dev.plist
```

### Start (re-register after a manual bootout)

Manual `bootstrap` is only needed if you have stopped the service with `bootout` and want to start it again without deleting and recreating the cluster.

```bash
launchctl bootstrap gui/$(id -u) \
  ~/.kanata/clusters/dev/io.kanata.kanata.dev.plist
```

### Restart

```bash
launchctl bootout gui/$(id -u) \
  ~/.kanata/clusters/dev/io.kanata.kanata.dev.plist
launchctl bootstrap gui/$(id -u) \
  ~/.kanata/clusters/dev/io.kanata.kanata.dev.plist
```

---

## Checking service status

```bash
launchctl print gui/$(id -u)/io.kanata.kanata.dev
```

Look at the `state` field. `running` means the process is alive. A non-zero `last exit code` indicates a crash — check the log.

---

## Image cache

The OCI image cache is stored under the cluster's artifacts directory:

```
~/.kanata/clusters/<name>/artifacts/
  images/       # OCI image layers and rootfs snapshots
  kernel/       # Linux kernel used by Pod VMs
  nat-kernel/   # kernel used by gateway VMs
```

To confirm the exact path for a running cluster, inspect the generated plist:

```bash
grep artifacts-dir ~/.kanata/clusters/dev/io.kanata.kanata.dev.plist
```

The value after `--artifacts-dir` is the path used by the running service.

There is **no automatic image garbage collection**. To free disk space, stop the cluster first, then remove unused entries under `artifacts/images/` manually.

```bash
# stop the cluster before touching the cache
launchctl bootout gui/$(id -u) \
  ~/.kanata/clusters/dev/io.kanata.kanata.dev.plist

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

## Related documents

- [Configuration Reference](configuration.md) — CLI flags and cluster configuration
- [Troubleshooting](troubleshooting.md) — common failures and FAQ
