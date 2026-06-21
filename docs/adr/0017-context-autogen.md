# ADR-0017 — kubectl Access with Just `brew install` (Automatic PKI Generation + Non-Destructive kubeconfig Merge)

- Status: Superseded by [ADR-0021](./0021-multi-cluster.md)
- Date: 2026-06-18
- Deciders: mazrean

> **[Superseded by ADR-0021]**
> In M20, kanata automatically generated PKI and admin kubeconfig on first startup,
> and non-destructively appended the context name `kanata` to `~/.kube/config`.
> With ADR-0021 (multi-cluster support), automatic singleton cluster creation is removed.
> The context name becomes per-cluster format `kanata-<name>` (e.g. `kanata-dev`),
> and PKI + kubeconfig generation happens at `kanata create cluster <name>` execution time.
> See [ADR-0021](./0021-multi-cluster.md) for details.

## Context

M19 completed the flow from `brew install` through launchd autostart, but a gap remained before the cluster was actually operable from kubectl (confirmed by hardware investigation).

### Gap 1: `~/.kube/config` does not exist → immediate crash

The launchd plist `ProgramArguments` does not pass `--kubeconfig`. The default is `~/.kube/config`, but this file does not exist in a clean environment immediately after `brew install`. As a result, `KubeConfig.from(...)` at `KanataCommand.swift:163` throws and kanata crashes immediately.

### Gap 2: PKI does not exist → CP materialize fails

CP materialize with `controlPlane=on` (default) assumes certificates exist at `~/.kanata/pki`, but the only way to generate PKI was `e2e/cp-bootstrap.sh` (uses openssl, e2e-only). The production path (brew install → launchd autostart) had no such generation step.

### Gap 3: kubectl context is not delivered to the user

Because PKI and admin kubeconfig are never created, the context for operating via `kubectl` is never appended to `~/.kube/config`.

## Decision

### 1. Swift-Native PKI Generation

Eliminate the openssl dependency and implement PKI generation entirely in Swift (owner A). Uses `apple/swift-certificates` + `swift-crypto` (RSA 2048 / SHA256).

On kanata startup (self-host mode), call `PKIBootstrapper.ensurePKI(...)` to idempotently generate the required certificates and keys under `~/.kanata/pki` (skip regeneration if both files already exist).

The generated files are fully equivalent to those produced by `e2e/cp-bootstrap.sh` (CN / O / SAN / extendedKeyUsage / basicConstraints / validity 3650 days).

### 2. Automatic admin kubeconfig Generation

`AdminKubeconfig.generate(...)` writes a kubeconfig with base64-embedded `ca.crt` / `admin.crt` / `admin.key` from `~/.kanata/pki` to `~/.kanata/admin.kubeconfig` (owner B).

| Field | Value |
|---|---|
| cluster name | `kanata` |
| context name | `kanata` |
| user name | `kanata-admin` |
| apiserver URL | `https://<podSubnet.2>:6443` |

For the production pod-subnet (`192.168.210.0`): `https://192.168.210.2:6443`.

### 3. Non-Destructive Merge into `~/.kube/config`

`KubeconfigMerger.mergeNonDestructive(...)` appends the cluster / user / context entries from `~/.kanata/admin.kubeconfig` to `~/.kube/config` (owner B).

- Existing entries with the same name are overwritten (idempotent across reinstalls). Everything else is preserved.
- `current-context` is not changed (existing cluster connections are not disrupted).
- If `~/.kube/config` does not exist, it is created (the `~/.kube/` directory is also created).
- Permissions 0600, atomic write (temp file + rename).

### 4. Self-Host Mode Detection

`controlPlane == "on"` and `--kubeconfig` left at default → **self-host mode**.  
PKI / admin kubeconfig are generated, and kanata itself uses `~/.kanata/admin.kubeconfig`.

`--kubeconfig` explicitly specified or `controlPlane == "off"` → **external cluster join mode**.  
No generation occurs; existing behavior is maintained (prevents M1–M19 regressions).  
e2e scripts (e.g. `e2e-m13.sh`) pass `--kubeconfig` explicitly and always fall into external cluster join mode.

To avoid brittle detection, the default value of `--kubeconfig` is defined as a sentinel constant (`KanataCommand.defaultKubeconfigPath`) in a single place and compared against the actual value.

### 5. Full Flow (Self-Host Mode)

```
kanata starts (controlPlane=on, self-host)
  └─ 1. PKIBootstrapper.ensurePKI(...)        → idempotently generate ~/.kanata/pki/*
  └─ 2. AdminKubeconfig.generate(...)          → ~/.kanata/admin.kubeconfig
  └─ 3. KubeconfigMerger.mergeNonDestructive   → append context "kanata" to ~/.kube/config
  └─ 4. Switch kanata's own connection target to ~/.kanata/admin.kubeconfig
  └─ 5. Existing KubeConfig.from(...) onward (CP materialize, etc.) continues as-is
```

Steps 1–4 execute before the current `KubeConfig.from(...)` call at `KanataCommand.swift:163`.

## Considered Alternatives

### Alternative A: Dedicated `~/.kanata/` files only (no append to ~/.kube/config)

Write only to `~/.kanata/admin.kubeconfig` and require the user to manually specify `kubectl --kubeconfig ~/.kanata/admin.kubeconfig`.

**Rejected because**: requires the user to take additional steps after `brew install`, which fails to achieve M20's goal of "kubectl access with just brew install."

### Alternative B: Automatically switch `current-context` to `kanata`

After the non-destructive append, rewrite `current-context` to `kanata`.

**Rejected because**: a user's default cluster connection changes unexpectedly. It is surprising for a common operation like `brew install` to change kubectl's active context as a side effect. `kubectl --context kanata` provides sufficient usability.

### Alternative C: Bundle openssl via Formula depends_on

Add the openssl used by `e2e/cp-bootstrap.sh` as a Homebrew dependency.

**Rejected because**:
- openssl is not bundled by default even on macOS 26, increasing runtime environment dependency
- Invoking shell scripts from a Formula cannot be embedded into launchd startup via plist
- A Swift-native implementation allows unit tests to directly verify certificate content (CN / O / SAN / EKU)

## Consequences

- After `brew install mazrean/tap/kanata`, context `kanata` is automatically appended to `~/.kube/config` on kanata's first startup. Users can operate with just `kubectl --context kanata get nodes`.
- `current-context` is not changed, so existing cluster connections are entirely unaffected.
- Generation is idempotent. Restarting kanata preserves the existing contents of `~/.kanata/pki` and `~/.kube/config` (to force PKI regeneration, manually delete `~/.kanata/pki`).
- e2e scripts pass `--kubeconfig` explicitly and fall into external cluster join mode, so existing M1–M19 tests do not regress.
- `apple/swift-certificates` / `swift-crypto` are added as new `Package.swift` dependencies.
- No changes to the launchd plist (`Formula/kanata.rb`). With `--control-plane` at its default `on` and `--kubeconfig` unspecified, self-host mode is active.
- There is a 1–2 minute wait while the VM starts and the control plane initializes. The context is appended when the kanata process starts (within a few seconds), but `kubectl --context kanata get nodes` does not succeed until the CP is Ready.
