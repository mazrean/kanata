# kanata Configuration Reference

This document covers all CLI flags for kanata.
Flag names, default values, and descriptions are taken directly from the source code (`Sources/kanata/KanataCommand.swift`).

---

## Switching Operating Modes

kanata has two operating modes. The mode is determined by the combination of `--control-plane` and `--kubeconfig`.

### self-host mode (default)

When `--control-plane on` (default) and `--kubeconfig` is not specified.

On startup, kanata automatically generates the PKI and kubeconfig, then launches the control plane (kube-apiserver / etcd / CoreDNS) on its own VM.

| Item | Path / Value |
|---|---|
| PKI directory | `~/.kanata/pki/` |
| admin kubeconfig | `~/.kanata/admin.kubeconfig` |
| kubeconfig for user's kubectl | `~/.kube/config` (context `kanata` appended non-destructively) |
| cluster name | `kanata` |
| context name | `kanata` |
| user name | `kanata-admin` |
| apiserver URL | `https://192.168.210.2:6443` (when pod-subnet is `192.168.210.0`) |

Connection commands:

```bash
kubectl --context kanata get nodes
# or switch context first
kubectl config use-context kanata
kubectl get nodes
```

Generation is idempotent. Restarting kanata preserves existing content in `~/.kanata/pki` and `~/.kube/config`.
The `current-context` in `~/.kube/config` is not changed.

### External cluster join mode

When `--kubeconfig <path>` is explicitly specified, or when `--control-plane off` is set.

Joins an existing cluster as a worker node. No automatic PKI or kubeconfig generation is performed.

```bash
# Join an existing cluster (same behavior as M1 through M19)
kanata \
  --control-plane off \
  --kubeconfig /path/to/kubeconfig
```

---

## kanata

### Basic flags

| Flag | Default | Description |
|---|---|---|
| `--kernel-path` | `.artifacts/kernel/vmlinux` | Path to the Linux kernel image used for Pod VMs |
| `--node-name` | `$(hostname)` | Node name to register with the cluster. Defaults to the hostname if omitted |
| `--kubeconfig` | `~/.kube/config` | Path to the kubeconfig file. If unset (default) and `--control-plane on`, treated as self-host mode: kanata auto-generates `~/.kanata/admin.kubeconfig` on startup and uses it as the connection target (determined by the `KanataCommand.defaultKubeconfigPath` constant) |
| `--kubelet-port` | `10250` | kubelet HTTPS port number |
| `--kube-context` | `""` (current context) | Kubernetes context name to use. Defaults to `current-context` if empty |
| `--artifacts-dir` | `.artifacts` | Directory for OCI image cache and rootfs images |
| `--run-dir` | `~/.kanata/run` | Runtime directory (PID files, etc.) |
| `--pod-subnet` | `192.168.200.0` | vmnet subnet base address for Pod IP allocation (e.g., `192.168.200.0`) |
| `--nat-kernel-path` | `.artifacts/nat-kernel/vmlinux` | Path to the NAT kernel image for the gateway VM |

### Authentication / authorization flags

| Flag | Default | Description |
|---|---|---|
| `--auth-mode` | `none` | Authentication mode. `none`: all endpoints unauthenticated, `enforce`: validates Bearer token via the TokenReview API, `rbac`: TokenReview + SubjectAccessReview, also returns 403 |

### CSR / bootstrap flags

| Flag | Default | Description |
|---|---|---|
| `--csr-mode` | `off` | How to obtain the kubelet serving certificate. `off`: self-signed certificate, `on`: obtain a CA-signed certificate via the Kubernetes kubelet-serving CSR |
| `--bootstrap-mode` | `off` | Node identity bootstrap method. `off`: use admin kubeconfig, `on`: submit a client CSR with a bootstrap token to obtain a node client cert |
| `--bootstrap-token` | `""` | Bootstrap token (required when `--bootstrap-mode on`). Generated with `kubeadm token create --ttl=0`, in `<id>.<secret>` format |

### Static pod flags

| Flag | Default | Description |
|---|---|---|
| `--static-pod-path` | `""` (disabled) | Directory to watch for static pod manifests. Disables the static pod feature if not specified. If specified, skips embedded manifest deployment regardless of the `--control-plane` setting |

### Control plane (CP) flags

Settings for the feature that deploys embedded CP static pod manifests at startup.

| Flag | Default | Description |
|---|---|---|
| `--control-plane` | `on` | Deploy embedded CP manifests. `on`: deploy the embedded template to `--cp-manifest-dir` and start, `off`: skip embedded deployment |
| `--cp-manifest-dir` | `~/.kanata/static-pods` | Directory where embedded CP manifests are deployed (used only when `--control-plane on`) |
| `--cp-pki-dir` | `~/.kanata/pki` | PKI directory (certificates and kubeconfig) referenced by CP components |
| `--cp-apiserver-ip` | `""` (derived as `.2` of podSubnet) | Fixed IP for the kube-apiserver Pod. When omitted, derived by appending `.2` to the first three octets of `podSubnet` (e.g., `192.168.200.2`) |
| `--cp-etcd-ip` | `""` (derived as `.3` of podSubnet) | Fixed IP for the etcd Pod. When omitted, derived by appending `.3` to `podSubnet` (e.g., `192.168.200.3`) |
| `--cp-k8s-version` | `v1.36.0` | Image version tag for kube-apiserver / kube-controller-manager / kube-scheduler |
| `--cp-etcd-version` | `3.5.16-0` | Image version tag for etcd |

### CoreDNS flags

| Flag | Default | Description |
|---|---|---|
| `--cp-dns-ip` | `""` (derived as `.4` of podSubnet) | Fixed IP for the CoreDNS Pod. When omitted, derived by appending `.4` to `podSubnet` (e.g., `192.168.200.4`) |
| `--cp-dns-config-dir` | `""` (uses `<runDir>/coredns`) | Host-side directory containing CoreDNS configuration files (`Corefile`, `cluster.hosts`) |
| `--cp-coredns-version` | `1.12.1` | Image version tag for CoreDNS |

---

## Configuration Examples

### self-host mode (default)

The configuration auto-started by launchd via `kanata create cluster dev`. No additional arguments are required.

```bash
# Equivalent to the default launchd plist startup (no args = self-host mode)
kanata \
  --kernel-path $(brew --prefix)/share/kanata/kernel/vmlinux \
  --nat-kernel-path $(brew --prefix)/share/kanata/nat-kernel/vmlinux \
  --pod-subnet 192.168.210.0
```

### Connect to an external cluster only (CP disabled)

```bash
kanata \
  --control-plane off \
  --kubeconfig /path/to/kubeconfig
```

### Start CP with custom PKI and IPs

```bash
kanata \
  --cp-pki-dir     ~/.kanata/pki \
  --cp-manifest-dir ~/.kanata/static-pods \
  --cp-apiserver-ip 192.168.200.2 \
  --cp-etcd-ip     192.168.200.3 \
  --cp-k8s-version  v1.36.0 \
  --cp-etcd-version 3.5.16-0
```

### Production-equivalent configuration with node identity + kubelet-serving CSR

```bash
kanata \
  --auth-mode rbac \
  --csr-mode on \
  --bootstrap-mode on \
  --bootstrap-token <id>.<secret>
```

---

---

## Multi-node configuration (ADR-0023)

Passing `--config <yaml>` to `kanata create cluster` lets you declare multiple virtual nodes within a single cluster.
Uses a kind-compatible YAML format. By design, N logical nodes are accommodated within a single process and a single vmnet reservation.

> **Note**: Multi-node features (per-node GatewayVM, cross-node communication, ClusterIP/egress) are still being implemented.
> At this time, the only finalized and implemented parts are `--config`-based ClusterDescriptor persistence and node naming conventions.
> Real-world validation of ClusterIP, DNS resolution, and pod egress will be done after N-17 integration is complete.

### Cluster configuration file (kind-compatible)

```yaml
# cluster.yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane   # implicit host CP (optional)
  - role: worker
  - role: worker
```

Accepted fields (v1):

| Field | Description |
|---|---|
| `kind` | Only `Cluster` is accepted |
| `apiVersion` | `kind.x-k8s.io/v1alpha4` (loosely accepted) |
| `nodes[].role` | `control-plane` or `worker` |

Unknown fields (`nodes[].labels`, `networking.*`, etc.) are warned about and ignored.
This is intended to allow passing a kind configuration file as-is.

### Creating a cluster

```bash
kanata create cluster dev --config cluster.yaml

# Expected output once fully implemented
kubectl --context kanata-dev get nodes
# NAME            STATUS   ROLES           AGE
# <host>          Ready    control-plane   1m
# dev-worker      Ready    <none>          1m
# dev-worker2     Ready    <none>          1m

# What you can verify right now: node count shown in get clusters
kanata get clusters
# NAME   NODES   ...
# dev    3       ...
```

### Node naming conventions

| Node | Name |
|---|---|
| control-plane | `--node-name` flag (default: hostname) |
| 1st worker | `<cluster>-worker` |
| 2nd worker and beyond | `<cluster>-worker2`, `<cluster>-worker3`, ... |

### Port / IP assignment (design values)

| Resource | Assignment |
|---|---|
| kubelet port (control-plane) | base port assigned by `KubeletPortAllocator` |
| kubelet port (worker i) | base + i |
| GatewayVM IP (control-plane) | `podSubnet.5` |
| GatewayVM IP (worker i) | `podSubnet.(5+i)` |

### Backward compatibility

When `--config` is omitted, kanata starts with a single node (host CP only), as before.
The existing `kanata create cluster <name>` command can be used without argument changes.

### Limitations

- All virtual nodes run on the same physical host and host IP (physical node failure isolation is not reproduced).
- GatewayVMs (microVMs) increase proportionally with the number of nodes, so memory consumption increases accordingly.
- At most one `role: control-plane` node is supported (HA CP is planned for the future).
- If a GatewayVM stops, pod networking for that node becomes unavailable (an accepted trade-off for development use).

Details: [../adr/0023-virtual-multi-node.md](../adr/0023-virtual-multi-node.md)

---

## Related Documents

- [Operations Guide](operations.md) — launchd operations, logs, daemon restart
- [Troubleshooting](troubleshooting.md) — common failures and FAQ
- [Getting Started](getting-started.md) — installation and quick start
