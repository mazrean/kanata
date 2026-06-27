# Installation Reference

## Requirements

- macOS 26 (Tahoe) or later, Apple Silicon (arm64)
- `kubectl` installed (e.g. `brew install kubectl`)

## Install

```bash
brew tap mazrean/tap
brew install mazrean/tap/kanata
```

`brew install` installs the `kanata` binary. No service is started until you create a cluster.

## Cluster lifecycle

### Create

```bash
kanata create cluster <name>
```

Creates the cluster, adds a `kanata-<name>` context to `~/.kube/config` (non-destructive), and starts it as a background launchd service that survives reboots.

**Cluster name rules:** `[a-z0-9-]`, up to 63 characters.

**Key flags:**

| Flag | Default | Description |
|---|---|---|
| `--config <file>` | — | kind-compatible cluster config YAML |
| `--pod-subnet <CIDR>` | auto-allocated | Pod IP address range |
| `--kubelet-port <port>` | auto-allocated (range 10250–10349) | Kubelet API port |
| `--node-name <name>` | machine hostname | Node name for the control-plane node |
| `--wait / --no-wait` | `--wait` | Wait for control plane to be ready before returning |
| `--timeout <seconds>` | `300` | Override the ready-wait timeout |

> On first launch, macOS may prompt for system permissions. Grant permission under **System Settings → Privacy & Security**.

### List

```bash
kanata get clusters
```

Example output:

```
NAME        STATUS    KUBELET-PORT  SUBNET           NODES  CONTEXT
dev         running   10250         192.168.100.0    1      kanata-dev
staging     running   10251         192.168.101.0    1      kanata-staging
```

Use `--json` for machine-readable output.

### Delete

```bash
kanata delete cluster <name>
```

Stops the background service, removes the context from `~/.kube/config`, and deletes the cluster state directory. Use `--force` to skip the confirmation prompt.

### Kubeconfig

Re-merge all clusters into `~/.kube/config` (e.g. after manually editing it):

```bash
kanata kubeconfig
```

Merge one cluster's kubeconfig into `~/.kube/config` (non-destructive):

```bash
kanata kubeconfig <name> --merge
```

Print a cluster's admin kubeconfig to stdout (pipe it or redirect to a file):

```bash
kanata kubeconfig <name>
```

## Where cluster data lives

| Path | Content |
|---|---|
| `~/.kanata/clusters/<name>/` | All cluster state |
| `~/.kanata/clusters/<name>/storage/etcd-data/` | etcd data (persists across restarts) |
| `~/.kanata/clusters/<name>/storage/pv/<pvName>/` | PVC backing directories |
| `~/.kanata/clusters/<name>/artifacts/images/` | Pulled container images |
| `/tmp/kanata-<name>.log` | Cluster log (current session) |

`kanata delete cluster` removes the entire state directory. Deleting the cluster permanently deletes all PVC data.

## Uninstall

Delete all clusters before uninstalling. `brew uninstall` removes the binary but does not deregister background services automatically.

```bash
# List clusters
kanata get clusters

# Delete each cluster
kanata delete cluster dev

# Uninstall the binary
brew uninstall mazrean/tap/kanata
```

---

See [Operations](operations.md) for logs and service status. See [Troubleshooting](troubleshooting.md) if the cluster fails to start.
