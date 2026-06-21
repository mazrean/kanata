# Build and Test

## Prerequisites

| Item | Requirement |
|---|---|
| OS | macOS 26 (Tahoe) or later; Apple Silicon (arm64) required |
| Xcode | Xcode 26 or later (Swift 6.3 + macOS 26 SDK + Testing.framework) |
| CLT alternative | CLT 26.5 (`export DEVELOPER_DIR=/Library/Developer/CommandLineTools`) |
| mise | Manages kind 0.32.0 / kubectl 1.36.1 / protoc 31 |
| Docker | Required for kind clusters and NAT kernel builds |

### Xcode vs CLT

The reference toolchain is Xcode 26. CLT-only environments also work when `DEVELOPER_DIR` is set, but `swift test` requires an additional Testing.framework search path. The Makefile `test` target handles this automatically.

```bash
# Using CLT 26.5 (for environments without Xcode)
export DEVELOPER_DIR=/Library/Developer/CommandLineTools
```

### Verify toolchain

```bash
make check-toolchain
```

Checks four conditions: arm64, macOS 26 or later, Swift 6.2 or later, and mise.

---

## Setup

### 1. Bootstrap

Installs mise tools and downloads the kata prebuilt kernel in one step.

```bash
make bootstrap
```

Internally runs `mise install` and `fetch-kernel`. Downloads the kata kernel archive (~170 MB), verifies its sha256, and places it at `.artifacts/kernel/vmlinux`.

### 2. Build the NAT kernel (first time only; requires Docker)

The kata prebuilt kernel has `CONFIG_NF_NAT` disabled, so DNAT/masquerade in the gateway VM does not work. A separate NAT-enabled kernel (linux-6.18.5) must be built.

```bash
# Step 1: Download the source archive (no Docker needed, ~150 MB)
make fetch-nat-kernel-source

# Step 2: Build with Docker (first run ~10 minutes)
make build-nat-kernel
```

Output: `.artifacts/nat-kernel/vmlinux`

If the Docker daemon is not running, this fails. `fetch-nat-kernel-source` alone does not need Docker, so the source can be fetched in advance. See `docs/adr/0005-gateway-vm-networking.md` for details.

### 3. Build the gateway VM container image (first time only; requires Docker)

Required if using M7 or later (gateway VM / Service / CoreDNS).

```bash
make build-gw-image
```

Output: `.artifacts/gw-image/` (OCI Layout format)

### 4. Build kanata-probe (first time only)

Required for the probe feature introduced in M15 and later. A static ARM64 binary injected into the VM via virtiofs.

```bash
make build-kanata-probe
```

Output: `.build/kanata-probe/kanata-probe`

---

## Build

```bash
make build
```

Performs a debug build with `swift build`, then code-signs the VM-related binaries. Code signing grants the entitlements needed to access the Apple Virtualization framework.

Build output is placed under `.build/<arch>-apple-macosx/debug/`.

To code-sign only:

```bash
make sign
```

---

## Unit Tests

```bash
make test
```

Runs tests with `swift test`. In CLT environments, ensure `DEVELOPER_DIR` is set (the Makefile auto-completes the Testing.framework search path).

---

## kind Cluster

Start a kind cluster before running e2e tests.

```bash
# Standard cluster (M1–M9 e2e)
make kind-up

# Teardown
make kind-down
```

Tests from M10 onwards (CSR TLS / node identity) use a dedicated cluster:

```bash
# M10-specific cluster (kubelet-certificate-authority enabled)
make kind-up-m10

# Teardown
make kind-down-m10
```

Cluster context names: `kind-kanata-dev` (standard) / `kind-kanata-m10` (M10 series)

---

## e2e Tests

### Overview

The `e2e/` directory contains acceptance test scripts for each milestone.

| Script | Scope | Required cluster |
|---|---|---|
| `e2e-m1.sh` | Node Ready/NotReady transition | kind-kanata-dev |
| `e2e-m2.sh` | Single-container Pod run + IP | kind-kanata-dev |
| `e2e-m3.sh` | init / multi-container / env / Volume / SA | kind-kanata-dev |
| `e2e-m4.sh` | kubectl logs | kind-kanata-dev |
| `e2e-m5.sh` | kubectl exec / exec -it | kind-kanata-dev |
| `e2e-m6.sh` | CrashLoop / probes / graceful | kind-kanata-dev |
| `e2e-m7.sh` | ClusterIP / CoreDNS / GatewayVM | kind-kanata-dev |
| `e2e-m8.sh` | image/rootfs GC + /metrics/resource | kind-kanata-dev |
| `e2e-m9.sh` | launchd persistent service + token auth | kind-kanata-dev |
| `e2e-m10.sh` | CSR TLS + SubjectAccessReview | kind-kanata-m10 |
| `e2e-m11.sh` | kubelet-csr-approver auto-approval | kind-kanata-m10 |
| `e2e-m12.sh` | node identity (bootstrap CSR) | kind-kanata-m10 |
| `e2e-m13.sh` | static pod + self-hosted control plane | kind-kanata-m10 |
| `e2e-m15.sh` | distroless probe + resolv.conf injection | kind-kanata-m10 |
| `e2e-m18.sh` | CoreDNS static pod relocation + DNS resolution | kind-kanata-m10 |
| `e2e-regression-m12.sh` | Full M1–M11 e2e regression (node identity configuration) | kind-kanata-m10 |

Helper scripts:

- `cp-bootstrap.sh` — PKI / kubeconfig generation (used by CP-related e2e from M13 onwards)
- `approve-csr.sh` — Manual CSR approval loop (used in M10; M11 onwards uses kubelet-csr-approver for automatic approval)

### How to Run

Running e2e tests via `make` targets is recommended; the Makefile handles prerequisite checks.

```bash
# Example: M1 e2e
make kind-up
make build
make e2e-m1

# Example: M7 e2e (requires NAT kernel + GW image)
make kind-up
make build
make build-nat-kernel   # requires Docker
make build-gw-image     # requires Docker
make e2e-m7

# Example: M12 e2e (requires CSR-capable cluster)
make kind-up-m10
make build
make build-nat-kernel
make e2e-m12
```

M10–M18 use the `kind-kanata-m10` cluster (kubelet-certificate-authority enabled).

### M15 Additional Prerequisites

```bash
make build-kanata-probe          # kanata-probe static binary
make build-probe-test-image      # distroless + static echo-server OCI image
make e2e-m15
```

### e2e requires real hardware

**All e2e tests run only on real macOS 26 / Apple Silicon hardware.** CI currently assumes a self-hosted runner; GitHub-hosted runners are not supported. Note that kanata Pods on a kind cluster must have `nodeSelector: type: virtual-kubelet` and appropriate tolerations — without them, the kind kubelet picks up the Pod and produces a false PASS.

### Regression Tests

Run all M1–M11 e2e tests together in node identity configuration (M12 onwards):

```bash
make kind-up-m10
make build
make build-nat-kernel
make build-gw-image
make e2e-regression-m12

# Specific milestones only
make e2e-regression-m12 REGRESSION_TARGETS="m5 m9 m10 m11"
```

---

## Cleanup

```bash
# Swift build cache only
make clean

# Build cache + everything under .artifacts/
make distclean

# Delete only rootfs .img files where no live shim exists
make gc-artifacts
```
