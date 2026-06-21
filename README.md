# kanata

A Swift-based node agent that joins a macOS (Apple Silicon) host to a Kubernetes cluster as a worker node.

- 1 Pod = 1 lightweight Linux VM (Apple Containerization framework)
- kubelet-compatible API (Node registration / Lease / Pod execution / logs / exec / stats) implemented from scratch in Swift
- Service (ClusterIP) / cluster DNS provided via kube-proxy + CoreDNS running inside a gateway VM

## Installation (Homebrew)

kanata can be installed via Homebrew on macOS 26 / Apple Silicon.

**Prerequisites**

| Item | Requirement |
|---|---|
| OS | macOS 26 (Tahoe) or later |
| Architecture | Apple Silicon (arm64) required. Intel Macs are not supported |

```bash
# add the tap and install
brew tap mazrean/tap
brew install mazrean/tap/kanata
```

After `brew install` completes, kanata does not auto-start anything. Create a cluster explicitly with `kanata create cluster <name>`.

> On first launch, macOS may prompt for system permissions (the vmnet framework). Grant permission under System Settings -> Privacy & Security.

**Create a cluster**

```bash
kanata create cluster dev
```

An independent launchd service (`io.kanata.kanata.<name>`) is registered and started for each cluster name.

**View logs**

```bash
tail -f /tmp/kanata-<name>.log   # specify the cluster name (e.g., /tmp/kanata-dev.log)
```

**Check startup state**

```bash
launchctl print gui/$(id -u)/io.kanata.kanata.<name>
```

**Uninstall**

Delete all clusters before running `brew uninstall`.

```bash
kanata delete cluster dev
brew uninstall mazrean/tap/kanata
```

---

## Requirements

| Item | Requirement |
|---|---|
| OS | macOS 26 or later (Apple Silicon) |
| Xcode | Xcode 26 or later (Swift 6.2 or later), or **CLT 26.5** as an alternative (`export DEVELOPER_DIR=/Library/Developer/CommandLineTools`) |
| Kubernetes | **1.36 or later** (see below) |
| Other tools | mise (manages kind 0.32.0 / kubectl 1.36.1 / protoc 31), Docker (for kind clusters) |

### Why Kubernetes 1.36+ is required

kanata's kubelet implementation only provides the `v5.channel.k8s.io` WebSocket codec and does not implement SPDY/3.1. The apiservers of K8s 1.35 and earlier use SPDY for backend connections on exec/attach, making them incompatible with kanata.

In K8s 1.36, KEP-4006 Phase 2 (`ExtendWebSocketsToKubelet`) became Beta and enabled by default, allowing the apiserver to use WebSocket pass-through when the kubelet declares `"ExtendWebSocketsToKubelet"` in `Node.status.declaredFeatures`. kanata depends on this feature (validated in spike S3).

## CP (control plane) embedded startup

By default, kanata starts CP static pods from embedded resources.
Use `--control-plane off` to disable this.

```bash
# Default behavior: generate manifests from the embedded template and start CP
kanata --kubeconfig ~/.kanata/m13-cp.kubeconfig

# Disable CP and only connect to an external cluster
kanata --control-plane off --kubeconfig /path/to/kubeconfig

# Change the PKI directory or IPs
kanata \
  --cp-pki-dir     ~/.kanata/pki \
  --cp-manifest-dir ~/.kanata/static-pods \
  --cp-apiserver-ip 192.168.200.2 \
  --cp-etcd-ip     192.168.200.3 \
  --cp-k8s-version  v1.36.0 \
  --cp-etcd-version 3.5.16-0
```

PKI/kubeconfig must be generated in advance with `e2e/cp-bootstrap.sh` (requires openssl).
`cp-bootstrap.sh` generates only the PKI and kubeconfig; manifest generation is handled automatically by kanata at startup.

When `--static-pod-path` is specified explicitly, the embedded manifests are not used and the manifests in the specified directory are used as-is.

## Out of scope

The following features are outside the scope of kanata. If specified, the Pod is set to `Failed` and an Event is recorded:

- NetworkPolicy
- CSI volumes / device plugins
- hostNetwork / hostPID / hostIPC
- Privileged containers / capabilities / seccomp / SELinux (Pod Failed + Event if specified)
- hostPath (considered for the future via an allowlist approach only)
- Direct Pod IP access from other nodes (Pod IPs exist within the Mac-local vmnet subnet)
- SPDY / connections to K8s 1.35 or earlier clusters

ConfigMap / Secret / emptyDir / downwardAPI / projected volumes are supported as of M3.

## Milestones

| M | Content | Acceptance criteria |
|---|------|--------------|
| M0 | Spikes S1-S4 | Results and decisions recorded in docs/spikes/ |
| M1 | Node registration + Lease | `kubectl get nodes` shows Ready; NotReady transition when kanata stops |
| M2 | Single-container Pod execution | Pod with toleration is Running; Pod IP shown in `kubectl get pod -o wide` |
| M3 | Full Pod features | multi-container / initContainers / env / ConfigMap / Secret / emptyDir / downwardAPI |
| M4 | logs | `kubectl logs -f` |
| M5 | exec / attach / portforward | Interactive shell via `kubectl exec -it` |
| M6 | restartPolicy / probes / graceful termination | CrashLoop reproduced, readiness reflected, SIGTERM grace period |
| M7 | Gateway VM | `<svc>.<ns>` resolution and ClusterIP communication from Pods. NodePort reachable from host |
| M8 | Production quality | kubectl top (/metrics/resource), image GC, Pod state recovery after daemon restart |

## Repository structure

```
.
+-- Sources/
|   +-- kanata/           # main daemon
|   +-- KanataCore/       # shared library
|   +-- KanataShimAPI/    # shim.proto + generated code
|   +-- NodeController/   # Node registration / Lease
|   +-- PodController/    # Pod watch + reconciler
|   +-- PodRuntime/       # VM lifecycle
|   +-- KubeletServer/    # kubelet HTTP/WebSocket server
|   +-- GatewayVM/        # gateway VM management
|   +-- spikes/           # M0 spikes (deleted after ADR adoption)
+-- Tests/
+-- docs/
|   +-- adr/              # architecture decision records
|   +-- spikes/           # spike result reports
+-- e2e/kind/             # kind cluster definitions
+-- signing/              # code signing entitlements
+-- images/gateway/       # gateway VM container image
+-- .artifacts/
|   +-- kernel/           # kata prebuilt kernel (downloaded with make fetch-kernel)
|   +-- nat-kernel/       # NAT kernel for gateway VM (built with make build-nat-kernel)
+-- Package.swift
+-- Makefile
+-- .mise.toml
```

## Development setup

```bash
# toolchain: when using CLT 26.5
export DEVELOPER_DIR=/Library/Developer/CommandLineTools

# install mise tools + download kata kernel
make bootstrap

# build the NAT kernel for gateway VM (requires Docker, first time only)
make fetch-nat-kernel-source
make build-nat-kernel

# build + code sign
make build

# unit tests
make test

# start kind cluster (required before running S3/S4 spikes)
make kind-up
```

### About the gateway VM kernel

The kata prebuilt kernel has `CONFIG_NF_NAT` disabled, so DNAT/masquerade
does not work in the gateway VM. `make build-nat-kernel` builds linux-6.18.5
using the `containerization` upstream `kernel/config-arm64`
(with NAT modules enabled). (Requires Docker, takes approximately 10 minutes.)
Output: `.artifacts/nat-kernel/vmlinux`. Details: `docs/adr/0005-gateway-vm-networking.md`

## Documentation

| Guide | Content |
|---|---|
| [User Guide](./docs/user/README.md) | Installation, configuration, operations, networking, and troubleshooting |
| [Developer Guide](./docs/dev/README.md) | Architecture, build, testing, and contributing |
