# kanata Configuration Reference

Most users need no configuration at all. `kanata create cluster dev` works with zero flags — subnet, ports, PKI, kubeconfig, and the control plane are all set up automatically.

This page documents what you can tune when the defaults do not fit.

---

## `create cluster` flags

```bash
kanata create cluster <name> [flags]
```

### Commonly used flags

| Flag | Default | Description |
|---|---|---|
| `--config <yaml>` | _(none)_ | Path to a kind-compatible cluster config file. Use this to create a multi-node cluster or to declare host port mappings. Omit for a single-node cluster with no port mappings. |
| `--pod-subnet <cidr>` | auto-allocated | Pod network subnet, e.g. `192.168.105.0`. kanata picks a free `/24` from `192.168.100.0`–`192.168.199.0` automatically. Only set this if you need a specific subnet. |
| `--kubelet-port <port>` | auto-allocated | kubelet HTTPS port (range 10250–10349). kanata picks a free port automatically. Only set this if you need a fixed port. |
| `--node-name <name>` | hostname | Node name to register for the control-plane node. Defaults to the machine hostname. |
| `--wait` / `--no-wait` | `--wait` | Wait for the cluster to be Ready before returning. Use `--no-wait` to return immediately after launchd registration. |
| `--timeout <seconds>` | `300` | Maximum seconds to wait when `--wait` is active. |

---

## Multi-node clusters

Multi-node support is fully implemented. Cross-node Pod-to-Pod traffic, ClusterIP, DNS, and egress all work out of the box.

**Limitations:** All nodes run on the same Mac — no physical failure-domain isolation. Each extra node adds a microVM, so memory grows with node count. Only a single control-plane node is supported; high-availability control plane is not available.

Pass `--config` with a kind-compatible YAML file to declare multiple nodes:

```bash
kanata create cluster dev --config cluster.yaml
```

### cluster.yaml format

`extraPortMappings` is **per-node**: it lives under each `nodes[]` entry, not at the top level. Both `containerPort` and `hostPort` are required in each mapping.

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30080   # must equal the Service's nodePort
        hostPort: 8080         # the port on your Mac; listenAddress defaults to 127.0.0.1
  - role: worker
  - role: worker
```

Common kind fields not used by kanata — such as `nodes[].labels`, `kubeadmConfigPatches`, `extraMounts`, and `networking.*` — are silently accepted, so you can paste an existing kind config and it works. Unrecognised keys (e.g. typos) are logged as warnings.

For how to reach Services on the Mac host using `extraPortMappings`, see [Networking: extraPortMappings](networking.md#advanced-extraportmappings).

### Node naming

| Node | Registered name |
|---|---|
| control-plane | `--node-name` flag (defaults to hostname) |
| 1st worker | `<cluster>-worker` |
| 2nd worker | `<cluster>-worker2` |
| Nth worker | `<cluster>-workerN` |

After creation you can confirm all nodes are Ready:

```bash
kubectl --context kanata-dev get nodes
# NAME             STATUS   ROLES           AGE
# my-mac           Ready    control-plane   2m
# dev-worker       Ready    <none>          2m
# dev-worker2      Ready    <none>          2m
```

---

## Related documents

- [Getting Started](getting-started.md) — first cluster in five minutes
- [Networking](networking.md) — ClusterIP, NodePort, LoadBalancer, DNS, and host access
- [Operations](operations.md) — logs, launchd start/stop/restart
- [Troubleshooting](troubleshooting.md) — common failures
