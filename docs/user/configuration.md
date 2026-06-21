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
| `--kubelet-port <port>` | auto-allocated | kubelet HTTPS port. kanata picks a free port automatically. Only set this if you need a fixed port. |
| `--node-name <name>` | hostname | Node name to register for the control-plane node. Defaults to the machine hostname. |
| `--wait` / `--no-wait` | `--wait` | Wait for the cluster to be Ready before returning. Use `--no-wait` to return immediately after launchd registration. |
| `--timeout <seconds>` | `300` | Maximum seconds to wait when `--wait` is active. |

### Paths resolved from the Homebrew install

The flags below exist but point to files installed by Homebrew. You do not need to set them under normal circumstances.

| Flag | What it points to |
|---|---|
| `--kernel-path` | Linux kernel image for Pod microVMs |
| `--nat-kernel-path` | Kernel image for the gateway VM |
| `--artifacts-dir` | OCI image cache and rootfs directory |
| `--probe-bin-dir` | Health-probe helper binary |
| `--gw-image-dir` | Gateway VM root image |

Only set these if you are testing a custom kernel build or pointing at an alternate artifact directory.

---

## Multi-node clusters

Multi-node support is fully implemented. Cross-node Pod-to-Pod traffic, ClusterIP, DNS, and egress all work out of the box.

Pass `--config` with a kind-compatible YAML file to declare multiple nodes:

```bash
kanata create cluster dev --config cluster.yaml
```

### cluster.yaml format

`extraPortMappings` is **per-node**: it lives under each `nodes[]` entry, not at the top level.
Both `containerPort` and `hostPort` are required in each mapping; an entry missing either field is skipped.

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

Accepted fields:

| Field | Values |
|---|---|
| `kind` | `Cluster` |
| `apiVersion` | `kind.x-k8s.io/v1alpha4` |
| `nodes[].role` | `control-plane` or `worker` |
| `nodes[].extraPortMappings[].containerPort` | NodePort value inside the cluster to expose (required) |
| `nodes[].extraPortMappings[].hostPort` | Port on the Mac host (required) |
| `nodes[].extraPortMappings[].protocol` | `TCP` or `UDP` |

Unknown fields (for example `nodes[].labels`, `networking.*`, or any other kind-specific keys) are logged as warnings and ignored. This means you can paste an existing kind config directly and it will work.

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

### Host access via extraPortMappings

`extraPortMappings` is read **only at `kanata create cluster` time**. To add or change a mapping on
an existing cluster you must delete and recreate it.

Because a Service's NodePort is normally auto-assigned, **pin a static `nodePort`** in the Service
spec so you know it in advance — then set `containerPort` in the cluster config to that same value:

```yaml
# cluster.yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30080   # must equal the Service's nodePort
        hostPort: 8080         # the port on your Mac
```

Then `localhost:8080` on your Mac forwards to NodePort `30080` in the cluster.

For ad-hoc access on a running cluster without any `extraPortMappings`, use `kubectl port-forward` instead —
see the [Networking guide](networking.md#reaching-services-from-your-mac) for the full host-access workflow.

### Honest limitations

- All nodes run on the same physical Mac. Physical failure isolation is not reproduced.
- Each additional node adds a microVM, so memory consumption grows with node count.
- Only a single control-plane node is supported. High-availability control plane is not available.

---

## Advanced (rarely needed)

kanata manages authentication, certificate signing, bootstrapping, and control-plane version selection automatically. The underlying mechanisms (auth modes, CSR handling, bootstrap tokens, component version pins) are intentionally not exposed as `create cluster` flags — the defaults work for local development without tuning.

If you are building on top of kanata or working on the kanata codebase itself, the developer guide covers these internals in detail.

---

## Related documents

- [Getting Started](getting-started.md) — first cluster in five minutes
- [Networking](networking.md) — ClusterIP, NodePort, LoadBalancer, DNS, and host-access workflow
- [Operations Guide](operations.md) — logs, launchd start/stop/restart
- [Troubleshooting](troubleshooting.md) — common failures and FAQ
