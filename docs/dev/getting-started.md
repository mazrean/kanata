# Getting Started with kanata Development

This guide walks you through building kanata from source, running a local cluster, and verifying that a Pod reaches Running state. It is the fastest path from zero to a working dev environment.

For the full make-target reference, toolchain deep-dive, and e2e catalog, see [build-and-test.md](build-and-test.md).

---

## Prerequisites

| Requirement | Detail |
|---|---|
| macOS 26 (Tahoe) or later | Apple Silicon (arm64) only — x86_64 is not supported |
| Xcode 26 | Provides Swift 6.2+ and the macOS 26 SDK; CLT-only also works (see [build-and-test.md](build-and-test.md)) |
| [mise](https://mise.jdx.dev/) | Pins kind, kubectl, protoc, Go — install with `curl https://mise.run \| sh` |
| Docker | Required for the NAT kernel build and the gateway VM image build |

Run the toolchain check at any point:

```bash
make check-toolchain
```

---

## One-Time Setup

These steps are **mandatory before you can create a cluster**. They only need to run once per machine (or after `make distclean`).

### Step 1 — Bootstrap

Downloads the kata prebuilt kernel (~170 MB, sha256-verified) and installs mise-managed tools (kind, kubectl, protoc, Go).

```bash
make bootstrap
```

### Step 2 — Fetch NAT kernel source

Downloads the Linux 6.18.5 source archive (~150 MB). No Docker required.

```bash
make fetch-nat-kernel-source
```

### Step 3 — Build the NAT kernel (requires Docker, ~10 min)

The kata prebuilt kernel does not have `CONFIG_NF_NAT` enabled, so DNAT and masquerade inside the gateway VM do not work. This step builds a NAT-enabled kernel using a Docker builder image.

```bash
make build-nat-kernel
```

Output: `.artifacts/nat-kernel/vmlinux`

### Step 4 — Build the gateway VM image (requires Docker)

Builds the OCI image used by the gateway VM (Alpine 3.21 + nftables + iproute2 + netcat-openbsd).

```bash
make build-gw-image
```

Output: `.artifacts/gw-image/` (OCI Layout)

### Step 5 — Build kanata-probe (requires Go from mise)

Compiles a static ARM64 Go binary that is injected into Pod VMs via virtiofs to drive liveness/readiness probes.

```bash
make build-kanata-probe
```

Output: `.build/kanata-probe/kanata-probe`

---

## The Inner Loop

Once the one-time setup is done, the day-to-day cycle is:

```bash
make build   # swift build + codesign VM binaries
make test    # swift test
```

`make build` runs `swift build` (debug) and then code-signs the VM-capable binaries with `signing/vm.entitlements`. Without the entitlement, the Apple Virtualization framework refuses to launch VMs.

---

## Bring Up a Local Cluster

### Install and create

```bash
make install-dev
```

This builds kanata (if not already built), builds kanata-probe, applies the VM entitlement signature, and installs `kanata` to `/usr/local/bin` and `kanata-probe` to `/usr/local/share/kanata/probe/`.

Running `install-dev` with `sudo` is fine if `/usr/local/bin` requires root access. However, `create cluster` must not run as root — it uses your user's launchd GUI session (`gui/<uid>`) and explicitly rejects `uid 0`. The Makefile's `create-cluster` target drops privileges automatically when invoked under `sudo`.

```bash
make create-cluster
```

This runs `kanata create cluster dev` and waits up to 300 seconds for the control plane to become ready. When it succeeds you will see:

```
Cluster 'dev' created. Try: kubectl --context kanata-dev get nodes
```

The kubeconfig context `kanata-dev` is automatically merged into `~/.kube/config`.

### Verify the node is Ready

```bash
kubectl --context kanata-dev get nodes
```

Expected output (NAME will be your hostname):

```
NAME            STATUS   ROLES           AGE   VERSION
your-host.local   Ready    control-plane   1m    v1.36.x
```

### Run a Pod and verify it reaches Running

```bash
kubectl --context kanata-dev run hello \
  --image=busybox:stable --restart=Never \
  -- sh -c 'echo hello && sleep 300'
```

Wait for it to start:

```bash
kubectl --context kanata-dev get pod hello -w
```

When `STATUS` is `Running`, verify logs and exec:

```bash
kubectl --context kanata-dev logs hello
# → hello

kubectl --context kanata-dev exec hello -- echo "exec works"
# → exec works
```

### Tear down

```bash
make delete-cluster
```

This runs `kanata delete cluster dev --force`, stops all Pod VMs, removes the launchd job, and removes the `kanata-dev` context from `~/.kube/config`.

---

## The "Make Your First Change" Loop

A realistic edit-test-verify cycle:

```bash
# 1. Edit source
vim Sources/kanata/…

# 2. Build
make build

# 3. Reinstall
make install-dev

# 4. Recreate the cluster (the running cluster uses the old binary via launchd;
#    the simplest way to pick up the new binary is to delete and recreate)
make delete-cluster
make create-cluster

# 5. Verify
kubectl --context kanata-dev get nodes
```

If your change only affects the CLI path (not the long-running `run-node` agent), you can test without recreating the cluster:

```bash
kanata get clusters
kanata kubeconfig dev
```

Run unit tests independently at any point:

```bash
make test
```

---

## Troubleshooting

**Control plane timeout (`make create-cluster` waits 300 s then fails)**

Check the node log:

```bash
cat /tmp/kanata-dev.log
```

Common cause: a stale `io.kanata.kanata` singleton from a previous version is holding the kubelet port. See [docs/user/troubleshooting.md](../user/troubleshooting.md).

**`kanata create cluster` exits immediately with "must run as your normal user"**

You ran `kanata create cluster` directly as root, or ran `make create-cluster` as bare root (e.g. via `su` without `SUDO_USER` set). Run the command as your normal user. Note that `sudo make create-cluster` is handled safely by the Makefile — it drops to `SUDO_USER` before invoking the binary.

**`make build-nat-kernel` fails with "Docker daemon is not running"**

Start Docker Desktop (or your Docker daemon) and retry.

**`kubectl --context kanata-dev get nodes` shows `NotReady`**

The control plane may still be starting. Wait 30 seconds and retry. If `NotReady` persists, check `/tmp/kanata-dev.log`.

**`make bootstrap` fails on mise**

Install mise first: `curl https://mise.run | sh`, then re-source your shell (`source ~/.zshrc` or open a new terminal).

For additional failure patterns and FAQ, see [docs/user/troubleshooting.md](../user/troubleshooting.md).
