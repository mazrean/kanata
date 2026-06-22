# Installation

## Prerequisites

| Item | Requirement |
|---|---|
| OS | macOS 26 (Tahoe) or later |
| Architecture | Apple Silicon (arm64) required. Intel Macs are not supported |
| Kubernetes | 1.36 or later (kanata's kubelet uses only the WebSocket streaming protocol `v5.channel.k8s.io`, which became the default in 1.36) |

## Installing via Homebrew

Add the mazrean/tap and install kanata.

```bash
brew tap mazrean/tap
brew install mazrean/tap/kanata
```

> After `brew install` completes, no service or daemon is started. Create a cluster explicitly with `kanata create cluster`.

### What gets installed

Homebrew installs the `kanata` binary plus the bundled Linux kernel images used by Pod and gateway VMs.

## Cluster lifecycle

### Create a cluster

```bash
kanata create cluster dev
```

Cluster names may use `[a-z0-9-]` (lowercase alphanumeric and hyphens, up to 63 characters).

Running `kanata create cluster` automatically performs the following steps.

| Step | Outcome |
|---|---|
| Allocate a subnet and kubelet port | The cluster gets a unique `/24` subnet and a dedicated port; no conflicts across multiple clusters |
| Generate the cluster PKI and admin kubeconfig | mTLS certificates and a ready-to-use admin kubeconfig are created |
| Merge a `kanata-dev` context into `~/.kube/config` | Non-destructive: your existing contexts and `current-context` are untouched |
| Register and start the cluster as a background launchd service | The cluster starts automatically and survives reboots |

> On first launch, macOS may prompt for system permissions (the vmnet framework).
> Grant permission under System Settings -> Privacy & Security.

The command waits until the control plane (kube-apiserver, etcd, CoreDNS) is ready before returning.

### List clusters

```bash
kanata get clusters
```

Example output:

```
NAME        STATUS    KUBELET-PORT  SUBNET           NODES  CONTEXT
dev         running   10250         192.168.100.0    1      kanata-dev
staging     running   10251         192.168.101.0    1      kanata-staging
```

Use `--json` to get machine-readable output.

### Delete a cluster

```bash
kanata delete cluster dev
```

Deletion automatically stops the launchd service, removes the context from `~/.kube/config`, and deletes the state directory `~/.kanata/clusters/dev/`.

Use the `--force` flag to skip the confirmation prompt.

### Re-merge kubeconfig

To re-append contexts for all clusters (e.g., after manually editing `~/.kube/config`):

```bash
kanata kubeconfig
```

To print the admin kubeconfig for a specific cluster to stdout:

```bash
kanata kubeconfig dev
```

## Logs and startup state

See [operations.md](./operations.md) for how to view cluster logs and check service status. If the cluster fails to start, see [troubleshooting.md](./troubleshooting.md).

## Uninstall

Delete all clusters before uninstalling. `brew uninstall` removes the binary but does not automatically deregister launchd services.

```bash
# List clusters
kanata get clusters

# Delete each cluster (example: dev)
kanata delete cluster dev

# Uninstall the binary
brew uninstall mazrean/tap/kanata
```

---

## Related

- [Getting Started](./getting-started.md) — from post-install startup to verifying a sample Pod
- [Configuration](./configuration.md) — changing the kubeconfig path, ports, subnets, and more
