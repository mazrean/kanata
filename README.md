# kanata

Real Kubernetes on macOS Apple Silicon — no Docker Desktop required. Each Pod runs as a native lightweight Linux microVM via the Apple Containerization framework. The control plane (apiserver, etcd, scheduler, controller-manager, CoreDNS) runs self-hosted inside microVMs. `kubectl` works out of the box.

---

## Why kanata?

| | kanata | kind | minikube / k3d | colima / OrbStack |
|---|---|---|---|---|
| Docker Desktop required | No | Yes | Yes | No |
| Pod isolation | VM per Pod | container | container | container |
| Real control plane | Yes (self-hosted) | Yes | Yes | Yes |
| Multi-node (kind-compatible config) | Yes | Yes | Yes (k3d) | No |
| macOS native virtualisation | Yes (Apple Containerization) | No | No | Partial |
| Persistence across restart | Yes (etcd + PVC) | No | Yes | Yes |
| External DNS from Pods | No | Yes | Yes | Yes |
| Pod IP reachable off-host | No | No | No | No |

**Strengths:**
- No Docker daemon or Docker Desktop — uses Apple's native virtualisation directly.
- Every Pod gets its own Linux VM: true VM-level isolation, not just a container namespace.
- Control plane is real (not mocked) and fully self-hosted.
- Multi-node clusters with a kind-compatible YAML config.
- `kubectl` context is wired up automatically on `create cluster`.

**Honest current limitations:**
- macOS 26 (Tahoe) + Apple Silicon only. No Intel support.
- Storage is host-path only: PVs are backed by directories on the macOS host, with no capacity enforcement. Deleting a cluster removes all PV data permanently.
- External DNS from Pods is not available (no external forwarder in CoreDNS).
- Egress from Pods to the internet works for IP destinations, but external hostname resolution does not.
- Pod IPs are local to the host and are not reachable from other machines.
- This is new software — expect rough edges.

---

## Requirements

| Item | Requirement | Reason |
|---|---|---|
| OS | macOS 26 (Tahoe) or later | Apple Containerization framework requires macOS 26+ |
| Architecture | Apple Silicon (arm64) | Apple Containerization is arm64-only |
| Kubernetes | 1.36 or later | kanata's kubelet implementation uses WebSocket only (`v5.channel.k8s.io`); K8s 1.36 enabled this path by default for exec/attach/logs |

---

## Install

```bash
brew tap mazrean/tap
brew install mazrean/tap/kanata
```

> On first use, macOS may prompt for system permissions (the vmnet framework). Grant access under **System Settings → Privacy & Security**.

---

## Quickstart

```bash
# Create a cluster named "dev"
kanata create cluster dev

# Verify the node is Ready (uses the auto-generated context)
kubectl --context kanata-dev get nodes

# Run a sample Pod
kubectl --context kanata-dev run hello \
  --image=ghcr.io/nicholasgasior/hello-golang:latest \
  --restart=Never

# Wait for it to be Running, then check logs
kubectl --context kanata-dev wait pod/hello --for=condition=Ready --timeout=60s
kubectl --context kanata-dev logs hello
```

For a full walkthrough — including multi-node clusters, NodePort access, and more — see the [Getting Started guide](./docs/user/getting-started.md).

---

## What works today

- **Single-node and multi-node clusters** — create with a kind-compatible YAML (`--config cluster.yaml`).
- **Pod execution** — multi-container, initContainers, env, ConfigMap, Secret, emptyDir, downwardAPI, projected volumes.
- **Persistent storage (PVC)** — a default `standard` StorageClass is provided out of the box. StatefulSets and workloads with `volumeClaimTemplates` work without any extra configuration. Backing directories live under `~/.kanata/clusters/<name>/storage/pv/` on the macOS host.
- **logs / exec / attach / port-forward** — all work via `kubectl`. `kubectl port-forward` is the easiest way to reach a Pod or Service from your Mac without any extra cluster config.
- **ClusterIP Services** — transparent Pod-to-Pod and Pod-to-Service routing within the cluster.
- **NodePort Services** — for browser-friendly host ports, declare `extraPortMappings` in your cluster config at create time and reach them via `localhost:<hostPort>`. See the [Networking guide](./docs/user/networking.md).
- **LoadBalancer Services** — a VIP is automatically assigned (`status.loadBalancer.ingress[].ip`); host access via `extraPortMappings`.
- **Ingress** — kanata does not bundle an Ingress controller, but standard controllers (e.g. Traefik) deploy and work. See the [Networking guide](./docs/user/networking.md).
- **Cluster DNS** — `<svc>.<ns>.svc.cluster.local` and short forms resolve via CoreDNS.
- **Automatic kubeconfig merge** — `~/.kube/config` is updated on `create cluster`; your current context is not changed.

---

## Storage / PVC

kanata includes a built-in `standard` StorageClass (provisioner: `kanata.io/host-path`). PVCs are provisioned automatically — no additional installation required.

```yaml
# Example: claim 1 Gi of persistent storage
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: my-data
spec:
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: 1Gi
  # storageClassName can be omitted; "standard" is the default
```

Each PV is backed by a directory under `~/.kanata/clusters/<name>/storage/pv/<pv-name>/` on the macOS host. Deleting the PVC removes the backing directory and all its contents.

etcd's data directory is also backed by a host-path volume (`~/.kanata/clusters/<name>/storage/etcd-data/`), so cluster state (Deployments, Services, etc.) survives a host reboot.

## Current limitations

- **External DNS not available** from Pods (no upstream forwarder).
- **NetworkPolicy is silently ignored** — objects can be created but have no effect.
- **PVC storage is host-path only** — the built-in `standard` StorageClass backs PVs with directories on the macOS host. There is no capacity enforcement and no multi-host or network-attached storage. Deleting a PVC with the default `Delete` reclaim policy permanently removes its data.
- **`hostPath` volumes in user Pod specs are not supported** — Pods that declare `volumes[].hostPath` directly are set to `Failed`. Use a PVC with the `standard` StorageClass instead.
- **Headless Services are not supported** — ClusterIP Services and DNS resolution work, but headless (`clusterIP: None`) is not implemented.
- **Pod IP not reachable off-host** — use Service (NodePort / LoadBalancer) for host access.
- **Unsupported Pod features** cause the Pod to enter `Failed` with a Warning Event: `hostNetwork`, `hostPID`, `hostIPC`, `privileged`, `capabilities.add`, `seccompProfile`, `seLinuxOptions`.
- **Single control plane** — HA control plane is not supported.
- **All nodes on one host** — multi-node does not simulate physical failure domains.

---

## Documentation

| Guide | Content |
|---|---|
| [User Guide](./docs/user/README.md) | Installation, configuration, networking, operations, troubleshooting |
| [Developer Guide](./docs/dev/README.md) | Architecture, build setup, testing, contributing |
