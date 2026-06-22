# kanata

Real Kubernetes on your Mac, without an always-on VM.

---

## Why kanata?

### Resource model

Nothing runs until you create a cluster. `brew install` starts no service or daemon. `kanata delete cluster` returns your Mac to zero background cost. There is no app to keep open.

kanata is a single native binary built on Apple's Containerization framework, which ships as part of macOS — no Docker Desktop, no container daemon.

Pods are on-demand microVMs (lightweight Linux virtual machines). Each Pod runs in its own microVM that is created when the Pod starts and freed when it stops. Your footprint tracks the workloads you actually run — you don't pre-size a fixed VM and pay for it whether it's full or empty.

**Honest nuance:** a *running* cluster is not free — it keeps five control-plane microVMs (kube-apiserver, etcd, scheduler, controller-manager, CoreDNS) plus one lightweight gateway microVM (~20 MB) per node. A single-node cluster at idle uses roughly 0.5–0.7 GB of RAM (varies with uptime and workload); each running Pod adds its own microVM on top of that. But kanata reserves no fixed VM up front: unlike kind, minikube, and colima, which hold a whole VM allocation whether busy or idle, its footprint tracks what you actually run — and drops to zero once no cluster exists.

### How kanata compares

| | kanata | kind | minikube | colima / OrbStack |
|---|---|---|---|---|
| Always-on background VM / daemon | None | Docker Desktop VM | Hypervisor VM | Shared Linux VM |
| Cost when no workloads run | ~Zero (no cluster → nothing runs) | Held VM allocation | Held VM allocation | Held VM allocation |
| Docker Desktop required | No | Yes | Some drivers | No |
| Pod isolation | microVM per Pod | container | container | container |
| Real, self-hosted control plane | Yes | Yes | Yes | Yes |
| Multi-node (kind-compatible config) | Yes | Yes | Via k3d | No |
| macOS-native virtualization | Yes (Apple Containerization) | No | No | Partial |
| Persistence across restart | Yes (etcd + PVC) | No | Yes | Yes |
| External DNS from Pods | Yes | Yes | Yes | Yes |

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

# Run a sample nginx Pod
kubectl --context kanata-dev apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: hello
spec:
  containers:
    - name: hello
      image: nginx:alpine
      ports:
        - containerPort: 80
EOF

# Wait until it is Running
kubectl --context kanata-dev wait pod/hello --for=condition=Ready --timeout=120s

# Check logs, then open in your browser via port-forward
kubectl --context kanata-dev logs hello
# port-forward runs in the foreground; open a new terminal or append & to background it
kubectl --context kanata-dev port-forward pod/hello 8080:80
# → http://localhost:8080
```

For a full walkthrough — including multi-node clusters, NodePort access, and more — see the [Getting Started guide](./docs/user/getting-started.md).

---

## What works today

- **Single-node and multi-node clusters** — create with a kind-compatible YAML (`--config cluster.yaml`).
- **Pod execution** — multi-container, initContainers, env, ConfigMap, Secret, emptyDir, downwardAPI, projected volumes, postStart/preStop lifecycle hooks, and liveness/readiness/startup probes (exec, httpGet, tcpSocket).
- **Persistent storage via PVC** — the built-in `standard` StorageClass provisions PVCs automatically; StatefulSet `volumeClaimTemplates` work out of the box. No extra setup required.
- **`kubectl logs` / `exec` / `attach` / `port-forward`** — all work via `kubectl`. Note: `attach -i` (interactive stdin) is accepted but stdin input is silently ignored.
- **ClusterIP, NodePort, and LoadBalancer Services** — a VIP is automatically assigned for LoadBalancer. For browser-friendly host ports, use `extraPortMappings` in your cluster config. See the [Networking guide](./docs/user/networking.md).
- **Ingress** — kanata does not bundle an Ingress controller, but standard controllers (e.g. Traefik) deploy and work. See the [Networking guide](./docs/user/networking.md).
- **Cluster DNS** — `<svc>.<ns>.svc.cluster.local` and short forms resolve via CoreDNS.
- **`kubectl top nodes` / `kubectl top pods`** — metrics-server is deployed automatically.
- **Automatic kubeconfig merge** — `~/.kube/config` is updated non-destructively on `create cluster`; your current context is untouched.

---

## Storage / PVC

kanata includes a built-in `standard` StorageClass. PVCs are provisioned automatically — no additional setup required. Storage is host-path backed and deleted with the cluster. For persistence behavior and etcd state across restarts, see [Operations](./docs/user/operations.md).

## Current limitations

**Platform & topology:**
- macOS 26 (Tahoe) or later, Apple Silicon (arm64) only. No Intel.
- Kubernetes 1.36+ required (kanata's kubelet speaks only the WebSocket streaming protocol, `v5.channel.k8s.io`).
- Single control-plane node only (no HA control plane).
- All nodes run on one Mac — no physical failure-domain isolation. Each extra node adds a microVM, so memory grows with node count.

**Networking:**
- Pod IPs are local to the Mac and not reachable from other machines. Reach workloads from the host via `kubectl port-forward`, or a NodePort/LoadBalancer Service with `extraPortMappings`.
- External hostname resolution works: CoreDNS forwards external queries to the Mac's active DNS resolvers, with `1.1.1.1`/`8.8.8.8` as fallback. Known limitation: on a split-horizon VPN whose DNS answers `REFUSED` for public names, external resolution can fail. Pods can also reach external IP addresses directly via NAT. Image pulls are unaffected (kanata pulls images using the Mac's own network).
- NetworkPolicy objects are accepted but NOT enforced — no traffic is filtered.
- Not supported: headless Services (`clusterIP: None`), ExternalName Services, sessionAffinity, topology-aware routing.

**Storage:**
- Host-path storage only (built-in `standard` StorageClass). No capacity enforcement, no network/multi-host volumes. Deleting a PVC (default `Delete` reclaim policy) removes its data; deleting the cluster removes all data permanently.
- `volumes[].hostPath` in a user Pod spec is not supported (Pod goes to `Failed`). Use a PVC instead.

**Unsupported Pod fields** — specifying any of these sends the Pod to `Failed` with a Warning Event:
`hostNetwork`, `hostPID`, `hostIPC`, `privileged`, `capabilities.add`, `seccompProfile` (container- and Pod-level), `seLinuxOptions` (container- and Pod-level).

---

## Documentation

| Guide | Content |
|---|---|
| [User Guide](./docs/user/README.md) | Installation, configuration, networking, operations, troubleshooting |
| [Developer Guide](./docs/dev/README.md) | Architecture, build setup, testing, contributing |
