# M20 Design Contract — kubectl access from a bare `brew install`

> This document is the **shared contract** for the M20 implementation team (5 members). Each assignee
> must strictly observe the interface boundaries defined here. Type signatures, paths, and naming in
> this document are the single source of truth.

## Background / Problem Being Solved

The production path (`brew install` → launchd auto-start) has the following gaps (confirmed by on-device investigation):

1. The `kanata` startup arguments in the launchd plist (`Formula/kanata.rb`) do not specify `--kubeconfig` =
   defaults to **reading** `~/.kube/config`. In production this file does not exist, and `KubeConfig.from(...)`
   at `KanataCommand.swift:163` throws and exits immediately.
2. CP materialize with `controlPlane=on` (default) at `KanataCommand.swift:299` assumes certificates exist at
   `~/.kanata/pki`, but there is no PKI generation step in the production path.
   The only tool that creates PKI/admin kubeconfig is `e2e/cp-bootstrap.sh` (openssl; e2e-only).
3. As a result, no kubectl context is delivered to the user.

## Decision (approved by user)

- **Non-destructive merge**: Append the generated admin kubeconfig to `~/.kube/config`.
  Existing clusters/contexts/users are preserved; `current-context` is **not changed**.
- **Native Swift port**: Eliminate the openssl dependency; implement PKI/kubeconfig generation in Swift.
  If PKI is absent at kanata startup, it is generated automatically.

## Overall Flow (self-host mode)

```
kanata startup (controlPlane=on, self-host)
  +-- 1. PKIBootstrapper.ensurePKI(...)        --> idempotently generates ~/.kanata/pki/*
  +-- 2. AdminKubeconfig.generate(...)          --> ~/.kanata/admin.kubeconfig
  +-- 3. KubeconfigMerger.mergeNonDestructive   --> appends context "kanata" to ~/.kube/config
  +-- 4. redirects kanata's own connection to ~/.kanata/admin.kubeconfig
  +-- 5. existing KubeConfig.from(...) onwards (CP materialize, etc.) unchanged
```

Steps 1–4 above execute **before** the current `KubeConfig.from(...)` at `KanataCommand.swift:163`.

## Self-host detection (regression guard)

- `controlPlane == "on"` and `--kubeconfig` left at its default → **self-host mode**.
  Generate PKI/admin kubeconfig; kanata uses it for its own connections.
- `--kubeconfig` explicitly specified (differs from default) or `controlPlane == "off"`
  → **external cluster join mode**. No generation occurs; existing behavior is preserved (M1–M19 regression guard).
  - e2e scripts (e2e-m13.sh, etc.) always pass `--kubeconfig` explicitly, so they always take this path.

To prevent the default detection from becoming fragile, the default value for `--kubeconfig` must be
defined as a sentinel constant in one place (e.g., `KanataCommand.defaultKubeconfigPath`) and compared
by value.

## Naming / Path Constants

| Purpose | Value |
| --- | --- |
| PKI directory | `~/.kanata/pki` (default for `cpPkiDir`, existing) |
| admin kubeconfig (used by kanata itself) | `~/.kanata/admin.kubeconfig` |
| merge target (user's kubectl) | `~/.kube/config` |
| cluster name | `kanata` |
| context name | `kanata` |
| user name | `kanata-admin` |
| apiserver URL | `https://<apiserverIP>:6443` (apiserverIP = `.2` of podSubnet) |
| production pod-subnet | `192.168.210.0` → apiserver `192.168.210.2` |
| certificate validity | 3650 days (following cp-bootstrap.sh) |

## Interface Contract (strictly enforced)

### Assignee A: `Sources/ControlPlane/PKIBootstrapper.swift`

```swift
public enum PKIBootstrapper {
    /// Idempotently generates a complete PKI set in pkiDir.
    /// Skips any certificate where both .crt and .key already exist (idempotent).
    /// Must be fully equivalent to cp-bootstrap.sh PKI generation:
    ///   CN / O (system:masters, etc.) / SAN / extendedKeyUsage / basicConstraints / validity.
    public static func ensurePKI(
        pkiDir: String,
        apiserverIP: String,
        etcdIP: String,
        logger: Logger
    ) throws
}
```

Files to generate (must exactly match steps 1–14 of `e2e/cp-bootstrap.sh`):
`ca.{crt,key}`, `etcd/ca.{crt,key}`, `front-proxy-ca.{crt,key}`, `sa.{key,pub}`,
`apiserver.{crt,key}`, `apiserver-kubelet-client.{crt,key}`,
`front-proxy-client.{crt,key}`, `etcd/server.{crt,key}`, `etcd/peer.{crt,key}`,
`etcd/healthcheck-client.{crt,key}`, `apiserver-etcd-client.{crt,key}`,
`controller-manager.{crt,key}`, `scheduler.{crt,key}`, `admin.{crt,key}`,
and `controller-manager.conf` / `scheduler.conf` (kubeconfig format; may reuse Assignee B's generator).

Implementation: `apple/swift-certificates` + `swift-crypto` (RSA 2048 / SHA256). No openssl.
Only **Assignee A** adds dependencies to `Package.swift`.

### Assignee B: `Sources/ControlPlane/AdminKubeconfig.swift` + `KubeconfigMerger.swift`

```swift
public enum AdminKubeconfig {
    /// Writes a kubeconfig with ca.crt/admin.crt/admin.key from pkiDir embedded as base64 to outPath.
    @discardableResult
    public static func generate(
        pkiDir: String,
        apiserverIP: String,
        outPath: String,
        clusterName: String,   // "kanata"
        contextName: String,   // "kanata"
        userName: String,      // "kanata-admin"
        logger: Logger
    ) throws -> String
}

public enum KubeconfigMerger {
    /// Non-destructively merges the cluster/user/context from adminKubeconfigPath into userKubeconfigPath.
    /// - Overwrites existing entries with the same name (idempotent on reinstall). All others are preserved.
    /// - Does not change current-context (keeps existing; may be unset only on a completely new file).
    /// - Creates userKubeconfigPath if absent, including parent directories.
    /// - Permissions 0600, atomic write (temp file + rename).
    public static func mergeNonDestructive(
        adminKubeconfigPath: String,
        into userKubeconfigPath: String,
        logger: Logger
    ) throws
}
```

Use the existing `Yams` dependency for YAML parsing/serialization.

### Assignee C: `Sources/kanata/KanataCommand.swift` integration

- Make the `--kubeconfig` default a sentinel constant and implement self-host detection.
- In self-host mode, call A then B before `KubeConfig.from(...)` (line 163), and redirect the kubeconfig path
  kanata reads to `~/.kanata/admin.kubeconfig`.
- On failure, log and continue as far as possible (consistent with existing catch around CP materialize).
- Depends only on the type signatures of A and B. May implement against this contract before A/B are complete.

### Assignee D: Distribution / Documentation

- `Formula/kanata.rb`: update post_install / caveats (note that PKI is auto-generated at kanata startup;
  the kubectl context is added to `~/.kube/config` and switched via `kubectl config use-context kanata`).
  Confirm with C whether launchd plist arguments need changes (generally not needed: controlPlane defaults to on).
- `docs/user/`: update getting-started / installation / configuration / networking.
  Document the flow where `kubectl --context kanata get nodes` works after a bare `brew install`.
  Explicitly note that current-context is not taken over.
- ADR: create `docs/adr/0017-context-autogen.md` (decision record).
- Do not touch code.

### Assignee E: Tests / e2e / Final Verification

- Unit tests: PKI idempotency (calling twice does not regenerate), CN/O/SAN/EKU verification of generated certs,
  kubeconfig non-destructive merge (existing contexts preserved, current-context unchanged, idempotent on re-run).
- Equivalence: verify that Swift-generated certs can start the CP equivalently to cp-bootstrap.sh (openssl) certs.
- e2e: add a flow for production-equivalent mode (`--kubeconfig` not specified, controlPlane=on) where
  `kubectl --context kanata get nodes` passes. Confirm that existing e2e (explicit `--kubeconfig`) does not regress.
- Report the final full build (`swift build`) and existing test green status to the orchestrator.
- Start after C is complete (test design may proceed earlier).

## Execution Waves

- Wave 1 (parallel): A, B, D
- Wave 2: C (after A/B complete — KanataCommand integration + full build)
- Wave 3: E (after C complete — verification)

Integration, final review, and build verification are performed by the orchestrator.
