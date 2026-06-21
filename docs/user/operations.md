# kanata Operations Guide

Operational procedures for running kanata continuously on macOS. Covers daily operations, log inspection, and basic incident response after installation.

---

## launchd daemon configuration

One launchd service runs per cluster.

| Service name | plist file | Binary | Role |
|---|---|---|---|
| `io.kanata.kanata.<name>` | `~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist` | `kanata` | vmnet network management, Pod VM startup, and the kubelet agent itself |

Running `kanata create cluster <name>` auto-generates the plist, registers it with launchd, and starts it. Manual `launchctl bootstrap` is not needed.

If you need to re-register manually (e.g., only the plist remains and you want to restart):

```bash
launchctl bootstrap gui/$(id -u) \
  ~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist
```

### Stop

```bash
launchctl bootout gui/$(id -u) \
  ~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist
```

### Restart

```bash
launchctl bootout gui/$(id -u) \
  ~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist
launchctl bootstrap gui/$(id -u) \
  ~/.kanata/clusters/<name>/io.kanata.kanata.<name>.plist
```

---

## Viewing logs

Log files are separate per cluster.

| File | Content |
|---|---|
| `/tmp/kanata-<name>.log` | kanata log for cluster `<name>` |

```bash
# tail in real time (for a cluster named dev)
tail -f /tmp/kanata-dev.log
```

The log level is currently fixed to `debug`. kanata writes debug logs to stdout (the log file).

---

## kanata responsibilities

| Responsibility | Owner |
|---|---|
| vmnet network creation and ownership | kanata (in-process) |
| Network connectivity to Pod VMs | kanata (in-process) |
| Pod IP allocation | kanata |
| GatewayVM startup, NAT, and ClusterIP proxy | kanata |
| CoreDNS static pod management | kanata |
| Node registration / Lease renewal | kanata |
| Pod lifecycle management | kanata |

All features, including vmnet network management, run within the `kanata` single binary.

---

## Image GC

The OCI image cache is stored under `--artifacts-dir` (default: `.artifacts`).

```
<artifacts-dir>/
  images/       # OCI image cache and rootfs images
  kernel/       # Linux kernel for Pod VMs
  nat-kernel/   # NAT kernel for GatewayVM
```

No automatic GC is available at this time (M8 not implemented). To manually remove unused images, operate on files under `<artifacts-dir>/images/`. Do this only while kanata is stopped.

---

## Pod state recovery after daemon restart

After kanata restarts, the state of existing running Pods is automatically restored. `PodRuntime` retrieves the VM state of running Pods on startup and continues managing them.

Note that when kanata restarts, the vmnet network is temporarily interrupted, so existing Pod VM network connectivity is temporarily lost until the restart completes.

---

## Related documents

- [Configuration Reference](configuration.md) — complete list of CLI flags
- [Troubleshooting](troubleshooting.md) — common failures and FAQ
