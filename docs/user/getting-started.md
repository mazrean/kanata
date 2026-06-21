# Getting Started

The fastest path to launching a Kubernetes cluster on a macOS (Apple Silicon) host and making it accessible via `kubectl`.

## Prerequisites

- macOS 26 (Tahoe) or later, Apple Silicon (arm64)

> See [Networking](./networking.md) for why Kubernetes 1.36 or later is required.

## Overview of operating modes

kanata has two operating modes.

| Mode | Condition | Purpose |
|---|---|---|
| **self-host mode** (default) | Created via `kanata create cluster <name>` | kanata itself launches the control plane. PKI and kubeconfig are generated automatically |
| **External cluster join mode** | `--kubeconfig <path>` explicitly specified | Joins an existing cluster as a worker node. No automatic PKI or kubeconfig generation |

This guide assumes **self-host mode** (default). See [Configuration](./configuration.md) for how to connect to an external cluster.

## 1. Install

```bash
brew tap mazrean/tap
brew install mazrean/tap/kanata
```

After `brew install` completes, kanata does not auto-start anything. Create a cluster in the next step.

See [Installation](./installation.md) for details.

## 2. Create a cluster

```bash
kanata create cluster dev
```

Running this automatically performs the following steps:

1. Allocate a subnet and kubelet port, saved to `~/.kanata/clusters/dev/cluster.json`
2. Generate the full PKI at `~/.kanata/clusters/dev/pki/` (idempotent)
3. Generate admin kubeconfig at `~/.kanata/clusters/dev/admin.kubeconfig`
4. Append context `kanata-dev` to `~/.kube/config` non-destructively
   - All existing clusters, contexts, and users are preserved
   - `current-context` is not changed
5. Register and start `io.kanata.kanata.dev` with launchd

> On first launch, macOS may prompt for system permissions (the vmnet framework).
> Grant permission under System Settings -> Privacy & Security.

Allow 1-2 minutes for the VMs to start and for the control plane (kube-apiserver, etcd, CoreDNS) to initialize.

To check startup progress:

```bash
tail -f /tmp/kanata-dev.log
```

## 3. Connect from kubectl

Once the context has been appended, you can interact with the kanata cluster using:

```bash
kubectl --context kanata-dev get nodes
```

To make the context your default:

```bash
kubectl config use-context kanata-dev
# --context kanata-dev can be omitted from now on
kubectl get nodes
```

Wait until the node name of the host running kanata (defaults to the hostname) shows as `Ready`. This normally takes 1-2 minutes.

## 4. Run a sample Pod

Regular Pods work as-is. Just like kind, no special nodeSelector or toleration is required (since M24, worker nodes and single-node clusters do not have a NoSchedule taint).

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: hello-kanata
spec:
  containers:
    - name: hello
      image: alpine:3.20
      command: ["sh", "-c", "echo hello from kanata && sleep 3600"]
```

```bash
kubectl --context kanata-dev apply -f hello-kanata.yaml
kubectl --context kanata-dev get pod hello-kanata -w
```

Once it shows `Running`, check the logs.

```bash
kubectl --context kanata-dev logs hello-kanata
# hello from kanata
```

## Next steps

- [Installation](./installation.md) — cluster management commands and migration procedures
- [Configuration](./configuration.md) — switching between self-host and external cluster join modes, ports, subnets, and more
- [Networking](./networking.md) — how ClusterIP and cluster DNS work, and what is out of scope
- [Troubleshooting](./troubleshooting.md) — what to do when a node does not become Ready
