# Build and Test Reference

This is the authoritative reference for kanata's build system, toolchain requirements, code signing, and test catalog.

For the onboarding happy path, see [getting-started.md](getting-started.md).

---

## Prerequisites and Toolchain

### Operating system and architecture

| Requirement | Value |
|---|---|
| macOS | 26 (Tahoe) or later |
| Architecture | Apple Silicon (arm64) — x86_64 is not supported |

`make check-toolchain` verifies all four conditions (arm64, macOS 26+, Swift 6.2+, mise) and prints a clear error with remediation instructions if any check fails.

### Xcode vs Command Line Tools

The reference toolchain is **Xcode 26.5** (Swift 6.3, macOS 26 SDK, Testing.framework).
The enforced minimum is **Swift 6.2** (`make check-toolchain` validates this).

CLT-only environments (Xcode not installed) also work when `DEVELOPER_DIR` is set:

```bash
export DEVELOPER_DIR=/Library/Developer/CommandLineTools
```

In CLT mode, `swift test` requires extra Testing.framework search paths. The Makefile `test` target detects `DEVELOPER_DIR` and passes the correct `-Xswiftc`/`-Xlinker` flags automatically — no manual intervention needed.

**Swift version requirement: 6.2 or later.** The Makefile enforces this via `check-toolchain`.

To switch between Xcode and CLT:

```bash
# Use Xcode 26
sudo xcode-select -s /Applications/Xcode26.app

# Use CLT
export DEVELOPER_DIR=/Library/Developer/CommandLineTools
```

### mise-managed tools

kanata uses [mise](https://mise.jdx.dev/) to pin tool versions. `.mise.toml` specifies:

| Tool | Version |
|---|---|
| kind | 0.32.0 |
| kubectl | 1.36.1 |
| protoc | 31.0 |
| go | 1.26.4 |

Go is required to build `kanata-probe` (the static ARM64 in-VM binary). The old documentation omitted Go; this was a bug.

Install mise and activate it, then run `mise install` (or `make bootstrap`, which calls it):

```bash
curl https://mise.run | sh
# re-source your shell, then:
mise install
```

### Docker

Docker is required for two one-time build steps:

- `make build-nat-kernel` — builds the NAT-enabled Linux kernel inside a Docker container
- `make build-gw-image` — builds the gateway VM OCI image using `docker buildx`

`make bootstrap` and `make build` do not require Docker.

---

## Make Target Catalog

### Bootstrap and kernels

| Target | What it does |
|---|---|
| `check-toolchain` | Validates arm64, macOS 26+, Swift 6.2+, mise. Exits non-zero on any failure. |
| `bootstrap` | Calls `mise install` then `fetch-kernel`. One-time setup; safe to re-run (idempotent). |
| `fetch-kernel` | Downloads the kata prebuilt kernel (kata-containers 3.17.0 arm64, ~170 MB), verifies sha256, extracts to `.artifacts/kernel/vmlinux`. No Docker required. |
| `fetch-nat-kernel-source` | Downloads Linux 6.18.5 source (~150 MB), verifies sha256. No Docker required. |
| `build-nat-kernel` | Builds a NAT-enabled Linux kernel using a Docker builder image. Depends on `fetch-nat-kernel-source`. Output: `.artifacts/nat-kernel/vmlinux`. ~10 min first run. |
| `build-gw-image` | Builds the gateway VM OCI image using `docker buildx` with `--output type=oci`. Output: `.artifacts/gw-image/` (OCI Layout). Requires Docker. |
| `build-kanata-probe` | Compiles a static ARM64 Go binary (`CGO_ENABLED=0 GOOS=linux GOARCH=arm64`). Output: `.build/kanata-probe/kanata-probe`. |
| `build-probe-test-image` | Builds a distroless + static echo-server OCI image used in probe e2e tests. Output: `.artifacts/probe-test-image/`. Requires Docker. |

### Build and code signing

| Target | What it does |
|---|---|
| `build` | Runs `swift build` (debug) then calls `sign`. Output: `.build/<arch>-apple-macosx/debug/`. |
| `sign` | Ad-hoc codesigns all VM-capable debug binaries (`kanata`, `spike-m23-vmnet-census`) with `signing/vm.entitlements`. |
| `sign-release` | Same as `sign` but targets release binaries in `.build/<arch>-apple-macosx/release/`. |
| `generate-version` | Writes `Sources/kanata/Version.swift` with the version from `KANATA_VERSION`. Used by CI before `swift build`. |

### Install and cluster lifecycle

| Target | What it does |
|---|---|
| `install-dev` | Builds kanata + kanata-probe, signs, and installs to `/usr/local/bin/kanata` and `/usr/local/share/kanata/probe/kanata-probe`. Override path: `DEV_INSTALL_DIR=~/.local/bin`. |
| `create-cluster` | Calls `install-dev` then runs `kanata create cluster <CLUSTER>`. Default `CLUSTER=dev`. Override: `make create-cluster CLUSTER=staging`. Waits up to 300 s for control plane readiness. |
| `delete-cluster` | Runs `kanata delete cluster <CLUSTER> --force`. Default `CLUSTER=dev`. |
| `kind-up` | Creates a kind cluster named `kanata-dev` using `e2e/kind/cluster.yaml`. Used only by the e2e harness — **not needed for normal dev clusters** (see note below). |
| `kind-down` | Deletes the `kanata-dev` kind cluster. |

> **kind vs. launchd**: The normal developer cluster (`make create-cluster`) is launchd-native. kind is only used by the multicluster/legacy e2e harness. You do not need kind to run kanata.

### Unit tests

| Target | What it does |
|---|---|
| `test` | Runs `swift test`. In CLT mode (`DEVELOPER_DIR` set), passes the necessary Testing.framework search paths automatically. |

### e2e tests

See the [e2e catalog](#e2e-catalog) section below.

| Target | What it does |
|---|---|
| `e2e-m23` | Runs `e2e/e2e-m23-multicluster-vmnet.sh` with `KANATA_E2E_HARDWARE=1`. |
| `e2e-m23-census` | Builds the vmnet census spike, then runs `e2e-m23` with `CENSUS_BIN` set. |
| `e2e-multinode` | Runs `e2e/e2e-multinode.sh` with `KANATA_E2E_HARDWARE=1`. |
| `e2e-storage` | Runs `e2e/e2e-storage.sh` with `KANATA_E2E_HARDWARE=1`. |
| `e2e-metrics` | Runs `e2e/e2e-metrics.sh` with `KANATA_E2E_HARDWARE=1`. |

### Spikes

| Target | What it does |
|---|---|
| `spike-m23-census-build` | Builds `spike-m23-vmnet-census` (release, scratch path `/tmp/kanata-m23-build`) and signs it. Prints usage examples. |
| `spike-m23-census-cap` | Builds the census binary and runs the lightweight `cap` subcommand. Default `CAP_MAX=3`. Override: `make spike-m23-census-cap CAP_MAX=5`. |

### Release

| Target | What it does |
|---|---|
| `release` | Builds release binaries (`swift build -c release`), signs them, runs `scripts/bundle.sh`. Requires all artifact prerequisites. Pass `KANATA_VERSION=v0.1.0`. |

### Cleanup and GC

| Target | What it does |
|---|---|
| `clean` | Runs `swift package clean` (removes `.build/`). |
| `distclean` | Runs `clean` then removes `.artifacts/`. Use when you want to re-run all one-time setup steps from scratch. |
| `gc-artifacts` | Deletes only `.artifacts/rootfs/*.img` files. Intermediate between `clean` and `distclean`. Skipped safely if kanata is running. |

---

## NAT Kernel: Why a Custom Kernel

The kata prebuilt kernel (kata 3.17.0) is built without `CONFIG_NF_NAT`. This means the gateway VM cannot perform DNAT or masquerade, which are required for Kubernetes Services (ClusterIP DNAT) and for traffic leaving the pod subnet. The NAT-enabled kernel (Linux 6.18.5) is built from the kernel config provided by the Apple containerization project, extended with `CONFIG_NF_NAT` and related options.

See [docs/adr/0005-gateway-vm-networking.md](../adr/0005-gateway-vm-networking.md) for the full rationale and the alternatives that were evaluated.

---

## Code Signing

kanata uses the Apple Virtualization framework (`Virtualization.framework`), which requires the `com.apple.security.virtualization` entitlement. The entitlement declaration lives in `signing/vm.entitlements`.

`make sign` and `make build` apply an ad-hoc signature (`codesign --force --sign -`) to these binaries:

- `kanata` — the main agent binary
- `spike-m23-vmnet-census` — the vmnet reservation measurement spike

Without the entitlement, `Virtualization.framework` raises a `VZError.notAllowed` at runtime.

`make sign-release` applies the same signature to the release build outputs.

---

## e2e Catalog

All e2e tests require real macOS 26 / Apple Silicon hardware. There is no CI workaround: VMs and launchd are mandatory. GitHub-hosted runners are not supported; a self-hosted runner is required.

> Note: the `m23` / `m10` in some script and target names are historical milestone tags retained because renaming would break tooling; they carry no meaning beyond the script's stated scope.

### Hardware opt-in

All e2e scripts skip silently (exit 0) unless `KANATA_E2E_HARDWARE=1` is set. The Makefile targets set this automatically.

### Where a cluster's files live

When debugging, a cluster's runtime state lives under `~/.kanata/clusters/<name>/`:

| Path | Contents |
|---|---|
| `run/pods/<uid>/logs/<container>.log` | Per-container stdout/stderr logs |
| `static-pods/` | Control-plane static Pod manifests |
| `pki/` | Cluster certificates and component kubeconfigs |
| `admin.kubeconfig` | Admin kubeconfig (also merged into `~/.kube/config`) |
| `cluster.json` | Cluster metadata (subnet, kubelet port, nodes) |

### Pod scheduling note for kind-hosted e2e

When e2e manifests schedule Pods onto a kind cluster that also has a kanata virtual node registered, **every Pod must include `nodeSelector: type: virtual-kubelet` and any required tolerations** for the kanata node. Without these, the kind kubelet picks up the Pod and produces a false pass. See `e2e/manifests/` for correct examples.

### e2e scripts

| Script | Make target | Scope |
|---|---|---|
| `e2e/e2e-m23-multicluster-vmnet.sh` | `make e2e-m23` | M23: vmnet reservation model — dual-cluster concurrency, no-reboot regression, vmnet headroom assertion |
| `e2e/e2e-multinode.sh` | `make e2e-multinode` | ADR-0023 multi-node: 3-node cluster, cross-node pod communication, ClusterIP DNS, backward-compat single-node |
| `e2e/e2e-ingress.sh` | (no make target) | Ingress: Traefik + whoami, LoadBalancer EXTERNAL-IP, HostPortProxy exec relay |
| `e2e/e2e-storage.sh` | `make e2e-storage` | M26: host-path default StorageClass, dynamic PVC provisioning, etcd persistence across run-node restart |
| `e2e/e2e-metrics.sh` | `make e2e-metrics` | metrics-server APIService availability, `kubectl top` nodes/pods, namespace deletion not stuck Terminating |
| `e2e/e2e-pod-lifecycle.sh` | (no make target) | Pod lifecycle: restart policies (Never/OnFailure/Always), exit codes, multi-container readiness, events, Pod IP, cross-pod networking |

> `e2e-ingress.sh` and `e2e-pod-lifecycle.sh` have no `make` target. Run directly:
>
> ```bash
> KANATA_E2E_HARDWARE=1 bash e2e/e2e-ingress.sh
> KANATA_E2E_HARDWARE=1 bash e2e/e2e-pod-lifecycle.sh
> ```

Helper scripts:

- `e2e/approve-csr.sh` — manual CSR approval loop (used when kubelet-csr-approver is not deployed)

### e2e-m23: multicluster vmnet acceptance test

**Test gates:**

- T0: prerequisite check, leftover cleanup, kubeconfig backup
- T1: create `dev` cluster, wait for CP ready
- T2: create `test` cluster, verify `dev` is still alive
- T3: dual-cluster concurrency check
- T4: vmnet exhaustion check (no error 1001 / `VMNET_FAILURE`)
- T5: create → delete → create regression on both clusters (no reboot required)
- T6: explicit deletion, verify context removed

**Prerequisites:** `make build` completed, kanata signed, vmnet reservation headroom available.

**Environment variables:**

| Variable | Default | Description |
|---|---|---|
| `KANATA_E2E_HARDWARE` | — | Must be `1` to run |
| `CENSUS_BIN` | — | Path to `spike-m23-vmnet-census`; headroom measured only when set |
| `VMNET_HEADROOM_MIN` | 20 | Minimum vmnet reservation headroom |
| `CP_BOOT_TIMEOUT` | 300 | Seconds to wait for cluster readiness |

**Run:**

```bash
make e2e-m23
# or with census:
make e2e-m23-census
```

> Warning: never SIGKILL the e2e process. SIGKILL prevents vmnet reservation cleanup; leaked reservations persist until reboot. Use SIGTERM (Ctrl-C).

### e2e-multinode: multi-node acceptance test

**Test gates:**

- T1: create cluster with `--config e2e/manifests/3node-cluster.yaml` → 3 nodes Ready
- T2: schedule Pods to each worker node via `nodeSelector` → Running, logs/exec pass
- T3: cross-node pod-to-pod communication
- T4: ClusterIP Service resolvable and reachable from pods on each node
- T5: single-node backward-compat (no `--config`) + existing control plane Running

**Environment variables:**

| Variable | Default | Description |
|---|---|---|
| `KANATA_E2E_HARDWARE` | — | Must be `1` to run |
| `CP_BOOT_TIMEOUT` | 300 | Seconds for `create cluster --timeout` |
| `POD_READY_TIMEOUT` | 120 | Seconds to wait for Pod Running |
| `CLUSTER_NAME` | `multinode-e2e` | Test cluster name |
| `COMPAT_CLUSTER` | `compat-e2e` | Backward-compat test cluster name |

**Run:**

```bash
make e2e-multinode
```

### e2e-ingress: Ingress + HostPortProxy acceptance test

**Test gates:**

- T0: prerequisites, cluster create with `extraPortMappings`
- T1: Apply Traefik, wait for Pod Ready
- T2: Apply whoami + Ingress, wait for Pod Ready
- T3: LoadBalancer EXTERNAL-IP assigned (hard fail)
- T4: Direct EXTERNAL-IP routing (soft fail — host→VIP route may be absent in some configurations)
- T5: `localhost:PROXY_PORT` via HostPortProxy exec relay (hard fail — this is the B2 path)

**Environment variables:**

| Variable | Default | Description |
|---|---|---|
| `KANATA_E2E_HARDWARE` | — | Must be `1` to run |
| `KANATA_BIN` | `.build/<arch>/debug/kanata` | kanata binary path |
| `CLUSTER_NAME` | `ingress-e2e` | Test cluster name |
| `CP_BOOT_TIMEOUT` | 300 | Seconds for cluster startup |
| `POD_READY_TIMEOUT` | 120 | Seconds to wait for Pod Running |
| `LB_WAIT_TIMEOUT` | 120 | Seconds to wait for EXTERNAL-IP |
| `PROXY_PORT` | 8080 | localhost port for the B2 port-forward |

**Run:**

```bash
make build
KANATA_E2E_HARDWARE=1 bash e2e/e2e-ingress.sh
```

### e2e-storage: StorageClass + PVC + etcd persistence acceptance test

**Test gates:**

- T0: prerequisites check, stale cluster cleanup, kubeconfig backup, single-node cluster creation, wait for 1 node Ready
- T1: default StorageClass `standard` exists with annotation `storageclass.kubernetes.io/is-default-class=true`
- T2: dynamic PVC provisioning -- PVC with no `storageClassName` defaults to `standard`, becomes Bound, PV auto-created with hostPath backing, host directory exists
- T3: writer Pod (pinned to virtual-kubelet, restartPolicy=Never) mounts PVC, writes `/data/marker`, reaches Succeeded; marker file verified on host
- T4: data persists across Pod lifecycles -- delete writer Pod, PVC stays Bound, reader Pod on same PVC finds marker (`MARKER_OK` in logs)
- T5: PVC deletion cascades to PV deletion (reclaimPolicy=Delete); PV disappears, host directory cleaned up
- T6: etcd persistence across run-node restart via `launchctl kickstart -k`
  - T6-a: create ConfigMap `etcd-persistence-probe`
  - T6-b: kube-system/etcd-data PVC is Bound
  - T6-c: restart run-node, wait for apiserver recovery
  - T6-d: ConfigMap survives restart
  - T6-e: etcd-data PVC still Bound after restart
- Tn: cleanup (EXIT trap) -- delete cluster, restore kubeconfig

**Prerequisites:** `make build` completed, kanata signed, real macOS hardware (vmnet + launchd).

**Environment variables:**

| Variable | Default | Description |
|---|---|---|
| `KANATA_E2E_HARDWARE` | -- | Must be `1` to run |
| `KANATA_BIN` | `.build/<arch>/debug/kanata` | kanata binary path |
| `CLUSTER_NAME` | `storage-e2e` | Test cluster name |
| `KUBE_CONFIG` | `~/.kube/config` | Kubeconfig merge target |
| `CP_BOOT_TIMEOUT` | 300 | Seconds for `create cluster --timeout` |
| `POD_READY_TIMEOUT` | 180 | Seconds to wait for Pod Running/Succeeded |
| `PVC_BIND_TIMEOUT` | 60 | Seconds to wait for PVC Bound |
| `PV_DELETE_TIMEOUT` | 60 | Seconds to wait for PV to disappear after PVC deletion |
| `NODE_RESTART_TIMEOUT` | 300 | Seconds to wait for apiserver after run-node restart |
| `NO_CLEANUP` | unset | Set to `1` to leave cluster running for manual probing |

**Run:**

```bash
make e2e-storage
```

### e2e-metrics: metrics-server + namespace deletion acceptance test

Guards the fix that adds a static route inside the kube-apiserver microVM for Service ClusterIP reachability. Before the fix, the metrics-server aggregated APIService was permanently `Available=False`, blocking both `kubectl top` and namespace deletion (namespace controller discovery fails on unavailable aggregated APIs, leaving namespaces stuck Terminating).

**Test gates:**

- T0: prerequisites check, stale cluster cleanup, kubeconfig backup, single-node cluster creation, wait for 1 node Ready
- T1: metrics APIService `v1beta1.metrics.k8s.io` `Available=True` -- polls until the condition flips (bounded timeout); direct indicator of apiserver-to-metrics-server ClusterIP reachability
- T2: `kubectl top nodes` returns at least one node row with CPU (e.g. `123m`) and memory (e.g. `456Mi`) data; bounded retry (metrics-server needs ~60 s scrape interval)
- T3: `kubectl top pods -A` returns at least one pod row with CPU/memory data; same bounded retry as T2
- T4: namespace deletion completes -- create namespace `e2e-nsdel` with a ConfigMap, delete it, poll until gone; regression gate for namespace-controller discovery bug (same root cause as T1)
- Tn: cleanup (EXIT trap) -- delete throwaway namespace, delete cluster, restore kubeconfig

**Prerequisites:** `make build` completed, kanata signed, metrics-server deployed as static pod/addon by kanata, real macOS hardware (vmnet + launchd).

**Environment variables:**

| Variable | Default | Description |
|---|---|---|
| `KANATA_E2E_HARDWARE` | -- | Must be `1` to run |
| `KANATA_BIN` | `.build/<arch>/debug/kanata` | kanata binary path |
| `CLUSTER_NAME` | `metrics-e2e` | Test cluster name |
| `KUBE_CONFIG` | `~/.kube/config` | Kubeconfig merge target |
| `CP_BOOT_TIMEOUT` | 300 | Seconds for `create cluster --timeout` |
| `METRICS_API_TIMEOUT` | 180 | Seconds to wait for APIService `Available=True` |
| `TOP_TIMEOUT` | 180 | Seconds to wait for `top nodes`/`top pods` to return data |
| `NS_DELETE_TIMEOUT` | 120 | Seconds to wait for namespace to disappear |
| `NO_CLEANUP` | unset | Set to `1` to leave cluster running |

**Run:**

```bash
make e2e-metrics
```

### e2e-pod-lifecycle: pod lifecycle QA

Tests pod lifecycle correctness across restart policies, exit codes, multi-container readiness, events, Pod IP verification, and cross-pod networking. Uses a PASS/FAIL/WARN tally model (not hard-fail-on-first-error) and prints a summary table at the end; exits 1 if any FAIL occurred.

**Test gates:**

- T0: prerequisites check, stale cluster cleanup, kubeconfig backup, cluster creation, namespace `qa-pod` created
- T1: `restartPolicy=Never`, exit 0 -- phase=Succeeded
- T2: `restartPolicy=Never`, exit 1 -- phase=Failed, exitCode=1
- T3: `restartPolicy=OnFailure`, exit 0 -- phase=Succeeded
- T4: `restartPolicy=OnFailure`, exit 1 -- CrashLoopBackOff (restartCount >= 1)
- T5: `restartPolicy=Always`, exit 0 -- restartCount >= 1
- T6: multi-container pod -- READY 2/2
- T7: Pod events: Scheduled + Started present
- T8: Pod IP in `.status.podIP` matches `ip addr` inside the pod
- T9: cross-pod wget (pod-a wget pod-b on port 8080, busybox httpd)
- Tn: cleanup (EXIT trap) -- delete namespace, delete cluster, restore kubeconfig

**Prerequisites:** kanata binary built and entitlement-signed, kubectl on PATH, real macOS hardware.

**Environment variables:**

| Variable | Default | Description |
|---|---|---|
| `KANATA_E2E_HARDWARE` | -- | Must be `1` to run |
| `KANATA_BIN` | `.build/<arch>/debug/kanata` | kanata binary path |
| `CLUSTER_NAME` | `pod-lifecycle-qa` | Test cluster name |
| `NS` | `qa-pod` | Test namespace |
| `KUBE_CONFIG` | `~/.kube/config` | Kubeconfig merge target |
| `CP_BOOT_TIMEOUT` | 300 | Seconds for `create cluster --timeout` |
| `POD_TIMEOUT` | 120 | Seconds to wait for Pod terminal/ready state |
| `CLBO_TIMEOUT` | 120 | Seconds to wait for CrashLoopBackOff |
| `RESTART_TIMEOUT` | 120 | Seconds to wait for restartCount >= 1 in Always policy |
| `NO_CLEANUP` | unset | Set to `1` to leave cluster for manual inspection |

**Run:**

```bash
make build
KANATA_E2E_HARDWARE=1 bash e2e/e2e-pod-lifecycle.sh
```

---

## e2e Manifests

`e2e/manifests/` contains cluster config YAMLs and workload YAMLs for e2e tests:

| File | Used by |
|---|---|
| `3node-cluster.yaml` | `e2e-multinode` — kind-compatible 3-node config (1 control-plane + 2 workers) |
| `ingress-cluster.yaml` | `e2e-ingress` — cluster config with `extraPortMappings` |
| `ingress.yaml` | `e2e-ingress` — Ingress resource |
| `traefik.yaml` | `e2e-ingress` — Traefik Deployment + Service |
| `whoami.yaml` | `e2e-ingress` — whoami Deployment + Service + Ingress |
| `kanata-node-rbac.yaml` | RBAC for kanata node identity |
| `kubelet-csr-approver.yaml` | Auto-CSR-approval Deployment |
| `bootstrap-token-rbac.yaml` | RBAC for bootstrap token authentication |

`e2e/kind/` contains kind cluster configs:

| File | Used by |
|---|---|
| `cluster.yaml` | `make kind-up` |
| `cluster-m10.yaml` | Legacy M10-series CSR TLS cluster (not referenced by any current make target) |

---

## CLI Reference

kanata is the main binary. Its subcommands are:

| Subcommand | Description |
|---|---|
| `kanata create cluster <name>` | Create a cluster and register with launchd. Waits for CP ready by default. |
| `kanata delete cluster <name>` | Stop a cluster and remove its state. `--force` skips the confirmation prompt. |
| `kanata get clusters` | List registered clusters (table format). `--json` for machine-readable output. |
| `kanata kubeconfig [<name>]` | Print or merge admin kubeconfig. With no argument, re-merges all clusters. `--merge` merges named cluster. |

`run-node` is an internal subcommand invoked by launchd. It is not intended to be run by hand.

### `create cluster` flags

| Flag | Default | Description |
|---|---|---|
| `--config <yaml>` | — | kind-compatible cluster config YAML. Omit for single-node. |
| `--pod-subnet <cidr>` | auto | Base pod subnet. Auto-allocated from `192.168.100.0–199.0` range. |
| `--kubelet-port <port>` | auto | kubelet port base. Auto-allocated from `10250+`. |
| `--kernel-path <path>` | `.artifacts/kernel/vmlinux` | Path to the kata prebuilt kernel. |
| `--nat-kernel-path <path>` | `.artifacts/nat-kernel/vmlinux` | Path to the NAT-enabled kernel. |
| `--artifacts-dir <dir>` | `.artifacts` | OCI cache and rootfs output directory. |
| `--node-name <name>` | hostname | Node name registered with Kubernetes. |
| `--no-wait` | — | Fire-and-forget: do not wait for CP readiness. |
| `--timeout <seconds>` | 300 | Timeout for CP readiness wait. |
| `--prob-bin-dir <dir>` | auto-detect | Directory containing `kanata-probe`. |
| `--gw-image-dir <dir>` | auto-detect | Directory containing the gw-image OCI Layout. |

The context name is always `kanata-<name>`. The Makefile default cluster name is `dev`.

---

## Cleanup

```bash
# Remove Swift build cache only
make clean

# Remove build cache + all of .artifacts/ (triggers full re-download on next bootstrap)
make distclean

# Remove only rootfs .img files (intermediate cleanup, safe while kanata is running)
make gc-artifacts
```
