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

Because etcd runs on an in-memory volume, **all Kubernetes objects are lost** when the process exits. There is no recovery of previous state: when the service restarts, it starts the cluster fresh from an empty etcd, and you will need to reapply your workloads.

In short: treat the cluster as ephemeral. If the service is restarted for any reason, plan to recreate your Pods, Deployments, Services, and other objects.

---

## Related documents

- [Configuration Reference](configuration.md) — CLI flags and cluster configuration
- [Troubleshooting](troubleshooting.md) — common failures and FAQ
