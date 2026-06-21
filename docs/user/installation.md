# Installation

## Prerequisites

| Item | Requirement |
|---|---|
| OS | macOS 26 (Tahoe) or later |
| Architecture | Apple Silicon (arm64) required. Intel Macs are not supported |
| Kubernetes | 1.36 or later |

## Installing via Homebrew

Add the mazrean/tap and install kanata.

```bash
brew tap mazrean/tap
brew install mazrean/tap/kanata
```

> After `brew install` completes, kanata does not auto-start anything. Create a cluster explicitly in the next step.

### What gets installed

| Path | Content |
|---|---|
| `$(brew --prefix)/bin/kanata` | kanata binary |
| `$(brew --prefix)/share/kanata/kernel/vmlinux` | Linux kernel for Pod VMs |
| `$(brew --prefix)/share/kanata/nat-kernel/vmlinux` | NAT kernel for the gateway VM |

## Cluster lifecycle

### Create a cluster

```bash
kanata create cluster dev
```

Cluster names may use `[a-z0-9-]` (lowercase alphanumeric and hyphens, up to 63 characters).

Running `kanata create cluster` automatically performs the following steps.

| Step | Location |
|---|---|
| Allocate subnet and kubelet port | `~/.kanata/clusters/dev/cluster.json` |
| Generate PKI | `~/.kanata/clusters/dev/pki/` |
| Generate admin kubeconfig | `~/.kanata/clusters/dev/admin.kubeconfig` |
| Append context to `~/.kube/config` (non-destructively) | `~/.kube/config` |
| Register and start launchd service | `io.kanata.kanata.dev` |

> On first launch, macOS may prompt for system permissions (the vmnet framework).
> Grant permission under System Settings -> Privacy & Security.

Allow 1-2 minutes for the control plane (kube-apiserver, etcd, CoreDNS) to initialize before using `kubectl`.

### List clusters

```bash
kanata get clusters
```

Example output:

```
NAME        STATUS    KUBELET-PORT  SUBNET           CONTEXT
dev         running   10250         192.168.100.0    kanata-dev
staging     running   10251         192.168.101.0    kanata-staging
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

## Viewing logs

```bash
tail -f /tmp/kanata-dev.log
```

## Checking the startup state

Check whether the launchd service is registered and running.

```bash
launchctl print gui/$(id -u)/io.kanata.kanata.dev
```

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
