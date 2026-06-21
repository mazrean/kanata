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

## Quick Start

### Create a cluster

```bash
kanata create cluster dev
```

Cluster names may use `[a-z0-9-]` (lowercase alphanumeric and hyphens, up to 63 characters). Name them based on purpose, such as `dev`, `staging`, or `ci`.

Running `kanata create cluster` automatically performs the following steps.

| Step | Location |
|---|---|
| Allocate subnet and kubelet port | `~/.kanata/clusters/<name>/cluster.json` |
| Generate PKI | `~/.kanata/clusters/<name>/pki/` |
| Generate admin kubeconfig | `~/.kanata/clusters/<name>/admin.kubeconfig` |
| Append context to `~/.kube/config` (non-destructively) | `~/.kube/config` |
| Register and start launchd service | `io.kanata.kanata.<name>` |

> On first launch, macOS may prompt for system permissions (the vmnet framework).
> Grant permission under System Settings -> Privacy & Security.

### Connect from kubectl

Allow 1-2 minutes for the VMs to start and for the control plane (kube-apiserver, etcd, CoreDNS) to initialize.

```bash
kubectl --context kanata-dev get nodes
```

The context name follows the format `kanata-<name>` (e.g., `kanata-dev`).

## Managing clusters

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

### Delete a cluster

```bash
kanata delete cluster dev
```

Deletion automatically stops the launchd service, removes the context from `~/.kube/config`, and deletes the state directory.

Use the `--force` flag to skip the confirmation prompt.

### Re-merge kubeconfig

To re-append contexts for all clusters (e.g., after manually editing `~/.kube/config`):

```bash
kanata kubeconfig
```

To print the admin.kubeconfig for a specific cluster to stdout:

```bash
kanata kubeconfig dev
```

## Viewing logs

```bash
tail -f /tmp/kanata-dev.log        # kanata (for a cluster named dev)
```

## Checking the startup state

Check whether the service is registered with launchd.

```bash
# kanata (for a cluster named dev)
launchctl print gui/$(id -u)/io.kanata.kanata.dev
```

## Stopping and uninstalling

### Delete clusters before uninstalling

`brew uninstall` removes the binary but does not automatically deregister launchd. Delete all clusters before uninstalling.

```bash
# list clusters
kanata get clusters

# delete a cluster (e.g., dev)
kanata delete cluster dev

# uninstall the binary
brew uninstall mazrean/tap/kanata
```

---

## Migrating from M19/M20 single-cluster setup

If you were using `brew install` from M19/M20, the singleton service (`io.kanata.kanata`) may still be registered with launchd. Follow these steps to migrate.

### 1. Stop and deregister the old service

```bash
launchctl bootout gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.kanata.plist
```

If the plist file is in `~/Library/LaunchAgents/`:

```bash
launchctl bootout gui/$(id -u) ~/Library/LaunchAgents/io.kanata.kanata.plist
rm -f ~/Library/LaunchAgents/io.kanata.kanata.plist
```

If the service is not registered, an error will occur but can be ignored.

### 2. Upgrade kanata to the latest version

```bash
brew upgrade mazrean/tap/kanata
```

### 3. Create a new cluster

```bash
kanata create cluster dev
```

The old singleton used the context name `kanata`. New clusters use the `kanata-<name>` format, so use `kubectl --context kanata-dev` instead of `kubectl --context kanata`.

The old context (`kanata`) remains in `~/.kube/config`. Remove it manually if no longer needed.

```bash
kubectl config delete-context kanata
kubectl config delete-cluster kanata
kubectl config delete-user kanata-admin
```

---

## Related

- [Getting Started](./getting-started.md) — from post-install startup to verifying a sample Pod
- [Configuration](./configuration.md) — changing the kubeconfig path, ports, subnets, and more
