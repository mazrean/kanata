# ADR-0022 — vmnet reservation model redesign: consolidating network ownership and VMs into pod-host

- Status: Proposed
- Date: 2026-06-20
- Deciders: mazrean

## Context

### Problem: multi-cluster hitting the vmnet reservation limit

ADR-0021 (M21) made it possible to start an independent process (`io.kanata.*.<name>`) per
cluster. However, because the vmnet network ownership model remains "1 pod = 1 vmnet reservation,"
the number of clusters that can run simultaneously is constrained by the vmnet reservation limit.

Currently, 1 cluster consumes **7+N** vmnet reservations:

| Source of reservation | Count | Location |
|---|---|---|
| netd's `vmnet_network_create` | 1 | `kanata-netd/main.swift:179` |
| gateway pseudo-pod shim (`create_with_serialization`) | 1 | `KanataPodShim.swift:588` |
| CP static pod (apiserver / etcd / cm / scheduler / coredns) shims | 5 | 1 reservation per shim |
| app pod N shims | N | 1 reservation per shim |

netd's `vmnet_network_create` accounts for 1; the remaining 6+N come from **separate processes**
making independent reservations per shim. The mechanism by which separate-process reservations
accumulate is described in "Root cause refinement" below (it is not `create_with_serialization`
itself but the fact that the shim is a separate OS process that matters).

Running K clusters simultaneously requires `K * (7+N)` reservations total, which exhausts the
limit multiplicatively. M21 separated processes per cluster, but the old reservation consumption
model remained, leaving "simultaneous cluster count" as a direct constraint.

### Root cause: macOS 26 "network is owned by the process" restriction

From `VZVmnetNetworkDeviceAttachment.h`:

> "a VM can only use the `network` that is created by the **same application process**.
> If a VM created by one application tries to use a `network` created by another application,
> starting the interface will fail."

ADR-0008 worked around this restriction with the scheme: "netd owns the network via
`vmnet_network_create` → distributes the raw `xpc_object_t` of `vmnet_network_copy_serialization`
over XPC → each shim **restores the network in its own process** via
`vmnet_network_create_with_serialization`." The L2 identity is shared.

**Root cause refinement (confirmed in spike-m23-vmnet-census, 2026-06-20)**:
The initial understanding — "`create_with_serialization` consumes one reservation per call" —
was **incorrect within the same process**. Measurements showed that deserializing the same blob
3 times within the same process consumed **0 reservations** (remaining reservations were
unchanged). The correct understanding is:

> **vmnet reservations are tied to "process × distinct network."** Deserializing within the
> same process is free.

Therefore, the true reason reservations grow in the current model is not that
`create_with_serialization` is called but that **1 pod = 1 separate process (shim)**. Each shim
holds a network as a **separate OS process**, which incurs 1 reservation per process
(= **cross-process is the root cause**).
This refines the rationale for Option A: the goal is not "stop deserializing" but
"**consolidate VMs into 1 process**." Dropping `create_with_serialization` / netd / NetdXPC in
the integrated option is primarily a **simplification** benefit (fewer processes, less XPC
distribution), not a reservation-reduction win.
Note: the per-cross-process reservation cost (N separate processes incurring N reservations) was
not directly measured in this spike; the evidence is the existing `spike-two-shim` and the
vmnet 1001 exhaustion symptoms observed in production (**requires confirmation**).

- vmnet reservation lifetime = `vmnet_network_ref`. Released by `CFRelease`;
  **not released when the process dies**.
- Host-wide concurrent `vmnet_network_create` limit = **32** (spike measurement; the 33rd call
  returns 1001=VMNET_FAILURE).
- On exhaustion, leaked reservations cannot be reclaimed; a **reboot is required**.
- M22 added graceful release via `@_silgen_name("CFRelease")` + SIGTERM handlers to netd /
  shim / `delete cluster`, enabling `create → delete → create` cycles without a reboot
  (`kanata-netd/main.swift:98-115`, `KanataPodShim.swift:538-557`).
  This ensures reservations are reliably returned but does not reduce the reservation count.

### Related ADRs

- **ADR-0004**: 1 pod = 1 shim process. Isolation to protect VMs from parent crashes. This
  ADR covers the consolidation of that model.
- **ADR-0008**: netd owns the network + distributes serialization to shims. This ADR revisits
  the "cross-process sharing" aspect.
- **ADR-0021**: per-cluster processes. This ADR adds a layer on top to reduce reservations to
  the cluster level.

## Decision

### Adopting Option A: consolidate VMs into the network-owning process

Rather than fighting macOS 26's "network is owned by the process" restriction, the
**network-owning process also hosts the VMs**.

- **A single per-cluster process creates one network via `vmnet_network_create` and attaches all
  pods in that cluster to it as `VZVirtualMachine` / `NATNetworkInterface(reference:)` on the
  same `vmnet_network_ref`.**
- Reservations drop to **per cluster (K clusters = K reservations)**.
  `K * (7+N)` → `K` (integrated option; `2K` for the alternative new-process option described
  later).
- Each pod remains an **independent microVM**. The only loss is "separate OS process per pod."
- This aligns with apple/container's native model (1 network manager process hosting many VMs).

This "per-cluster network-owning + VM-hosting process" is referred to in this ADR as the
**pod-host**.

### Key fork: integrate netd into pod-host vs. create a separate new process

| | Integrated option (first candidate) | Separate new-process option (Option B) |
|---|---|---|
| Configuration | Abolish netd; pod-host directly owns `vmnet_network_create` | Keep netd; add pod-host as a new separate process |
| How pod-host obtains network | Calls `vmnet_network_create` itself | Receives blob from netd and calls `create_with_serialization` |
| Reservations per cluster | **1** | 2 (netd: 1 + pod-host deserialization: 1) |
| `create_with_serialization` | **Not used at all** | Used (increases reservations) |
| Existing assets | Discard netd / XPC blob distribution | Keep netd and NetdXPC as-is |

**The integrated option minimizes reservations.** If pod-host directly owns the network via
`vmnet_network_create`, it can attach all VMs to the same network without ever calling
`create_with_serialization`, achieving 1 reservation per cluster.
The cross-process serialization sharing in ADR-0008 was always a workaround for "hosting VMs in
separate processes"; if VMs are returned to the network-owning process, it is no longer needed.

Therefore **the first candidate is the integrated option (netd eliminated; pod-host directly
owns `vmnet_network_create`)**.

**Confirmed by measurement (spike-m23-vmnet-census, macOS 26 real hardware, 2026-06-20.
Details in `docs/spikes/07-m23-vmnet-census.md`)**:

- Concurrent `vmnet_network_create` real limit = **32** (33rd call returns 1001=VMNET_FAILURE).
  = maximum simultaneous clusters under the integrated option.
- Shared a **single ref obtained from 1 `vmnet_network_create`** across 3
  `NATNetworkInterface(reference:)` and started 3 VMs → all VMs started, each VM-to-gateway
  ping PASS, VM-to-VM ping PASS (L2 sharing maintained), remaining reservations unchanged
  before and after startup → **3 VMs consumed only 1 reservation** (Option A technically
  confirmed). Reservations are per network, not per pod count.
- In-process `create_with_serialization` **consumes 0 reservations**: deserializing the same
  blob 3 times within the same process left remaining reservations unchanged.
  → Reservations are tied to "process × distinct network," not to deserialize count (confirming
  the root cause of the separate-new-process option / old model).

This confirms by measurement that "1 reservation per cluster in the integrated option" satisfies
the acceptance criterion (2 simultaneous clusters) against the limit of 32 (theoretically up to
32 simultaneous clusters regardless of pod count). **The measurement gate is met**; implementation
can proceed.

### pod-host definition and lifecycle

The run-node process (`kanata run-node --cluster <name>`, launchd `io.kanata.kanata.<name>`)
already hosts PodController / PodRuntime (`PodRuntimeImpl`) / GatewayVM
(`KanataCommand.swift:591` `PodRuntimeImpl(...)`, `:724` `GatewayVM(...)`). The shim is simply
spawned from this same process by `PodRuntimeImpl`; the center of responsibility is already on
the run-node side.

**This ADR promotes the run-node process itself to pod-host**:

- run-node owns one network via `vmnet_network_create` (integrated option).
- Instead of spawning shims, `PodRuntimeImpl` **starts `LinuxPod` directly in-process**.
- The netd job (`io.kanata.netd.<name>`) is **abolished or downgraded** by the consolidation.
  - Abolished: pod-host holds the network directly, so the netd process is unnecessary.
    Consolidate launchd plist (`LaunchdManager.netdPlistContent`) and bootstrap
    (`bootstrapNetd`) into a single pod-host startup. `create_with_serialization` path and
    NetdXPC are also candidates for removal.
  - Downgraded: keep netd for compatibility but remove network ownership, demoting it to
    metadata distribution only (abolition is preferred).
- launchd becomes **1 cluster = 1 job** (pod-host), simplifying the 2-job structure
  (`io.kanata.netd.<name>` + `io.kanata.kanata.<name>`) from ADR-0021 to 1 job (requires
  `LaunchdManager` / `Create/DeleteCluster` changes).

### Migration of existing components

The core change is replacing **"1 pod = 1 shim process"** with
**"1 pod instance in-process on pod-host"**. Currently, `PodRuntimeImpl` spawns shims and
communicates with them via `KanataShimAPI` gRPC over UDS (`CreatePod` / `StopPod` / `Status` /
`Statistics` / `Exec`) (`PodRuntimeImpl.swift` throughout). `bootVM`
(`KanataPodShim.swift:575`) is the actual VM startup implementation.

The `PodRuntime` protocol (`PodRuntime.swift:109`) boundary **appears maintainable**.
`startPod` / `stopPod` / `getPodStatus` / `recoverPods` / `allocatePodIP` / `setExitCallback` /
`stopAllPods` form an abstraction that can hide the internal implementation (shim spawn vs.
in-process startup). PodController and above should require no changes (requires verification:
semantic change to `recoverPods` — described below).

Two migration approaches exist:

| | In-process Swift API (replace gRPC) | Maintain loopback (keep UDS gRPC) |
|---|---|---|
| `CreatePod` etc. | Port `bootVM` logic into a function in `PodRuntimeImpl`; start `LinuxPod` directly | Keep a gRPC server in pod-host; connect to self over UDS |
| Reservation/process reduction | **Maximum** (shim processes eliminated) | Processes eliminated but gRPC stack remains |
| Preserving shim logic | Requires porting `KanataPodShim.swift` as functions | Can reuse `PodShimService` mostly as-is |
| Exec stream compatibility | Rebuild bidi streaming as in-process async API (re-implement `Exec` bridge code) | Can preserve `Exec` bidi stream as-is |
| Crash isolation (ADR-0004) | Lose per-pod OS process isolation (VM isolation maintained) | Same (process is 1 even with loopback) |

**In-process Swift API is the first candidate.** The main purpose of this task is to reduce
reservations and processes; keeping the loopback option still leaves the gRPC stack and UDS even
with a single process, providing thin simplification gains.
However, since porting the `Exec` bidi streaming (`KanataPodShim.swift:275-444` Task A/B/C
structure) is heavy, **a hybrid that temporarily keeps only Exec on loopback** is also an
acceptable implementation-stage option (requires PoC verification).

Existing behaviors to maintain within the consolidated process (currently guaranteed by shim /
`PodRuntimeImpl`):

- **Crash restart / restartPolicy / backoff**: replace the "shim stop → re-spawn" logic in
  `triggerRestart` / `performRestart` (`PodRuntimeImpl.swift:1197-1394`) with "VM stop → restart
  in-process." restartCount / backoff / lastState for CrashLoopBackOff can be preserved as-is.
- **Exit code propagation**: the shim writes the representative container exit code to a
  `<socket>.exit` file, which `PodRuntimeImpl.readShimExitCode` reads
  (`KanataPodShim.swift:560`, `PodRuntimeImpl.swift:1174`). In-process, the return value of
  `waitContainer` can be held directly in memory, replacing file-based propagation with
  **in-memory state**. However, persisting for recovery after pod-host crash is also an option
  (requires confirmation).
- **virtiofs injection**: `Mount.share` for kanata-probe (`KanataPodShim.swift:739`) /
  resolv.conf injection (`injectResolvConf`) move to the in-process `LinuxPod` startup logic
  as-is.
- **Per-pod IP allocation**: `PodRuntimeImpl.allocateIP` (`:747`) is already on the pod-host
  side (`PodRuntimeImpl`) and requires no changes.
- **NATNetworkInterface creation**: currently the shim deserializes a blob and creates it via
  `refBox.ref` (`KanataPodShim.swift:702`). In the integrated option, pod-host passes the
  `vmnet_network_ref` it owns directly to each pod's `NATNetworkInterface(reference:)` (no
  deserialization needed).

### vmnet lifecycle and safety

In the integrated option, a single process holds **1 `vmnet_network_ref` and N
`NATNetworkInterface` instances**.

Graceful release order (following the M22 netd / shim approach):

1. Receive SIGTERM → disable default disposition with `signal(SIGTERM, SIG_IGN)`, then trigger
   handler via DispatchSource / `sigwait`
   (`kanata-netd/main.swift:98`, `KanataPodShim.swift:81`).
2. Stop all pod VMs with `pod.stop()` (strictly observe VM → network order; bring down
   interfaces first). `stopAllPods` (`PodRuntimeImpl.swift:392`) already handles this concurrent
   stop.
3. Finally **`CFRelease` the `vmnet_network_ref` exactly once**.
   - In the integrated option there is only one ref, so a double-release guard is simple (a
     single `vmnetReleased` flag; `KanataPodShim.swift:131`).
   - Interfaces are ARC-managed. Only the ref is explicitly released via
     `@_silgen_name("CFRelease")`.
4. **SIGKILL is strictly prohibited** (causes leak → exhaustion → reboot). pod-host must rely
   on launchd's graceful stop to avoid receiving SIGKILL. `stopAllPods` is already guaranteed
   not to use SIGKILL (`PodRuntime.swift:148`).

Concern (requires design work): because pod-host hosts many VMs, the time from SIGTERM to
all-VMs-stopped + ref-released is longer than for a single shim. If launchd's `ExitTimeOut` /
grace period is insufficient, it will escalate to SIGKILL and cause a leak. The M22 grace design
must scale with the pod count (requires confirmation).

### SPOF / isolation tradeoff

- **SPOF**: if pod-host crashes, all pods in that cluster lose their network (and, in the
  integrated option, their VMs too). This is **equivalent to or slightly worse than** the current
  netd SPOF (ADR-0008: "if kanata-netd crashes, all pod networks on the node are lost"),
  because VMs are also brought down.
- **Loss of per-pod process isolation**: ADR-0004's "VM survives parent crash" and "separate OS
  process per pod" guarantees are lost. However, VM-level isolation (each pod in its own
  independent microVM) is maintained.
- **Justification**: apple/container ships in production with a "1 network manager process
  hosting many VMs" model, providing upstream precedent. The benefit of enabling multi-cluster
  outweighs the loss of process isolation.
- Impact localization: pod-host is **per-cluster**, so a pod-host crash in one cluster does not
  propagate to other clusters (cross-cluster process isolation from ADR-0021 is maintained).

## Consequences

### Positive

- vmnet reservation consumption drops from **per VM count to per network (per cluster)**,
  making multi-cluster viable. The integrated option uses 1 reservation per cluster. 2
  simultaneous clusters (dev/test) is the acceptance criterion.
- launchd jobs per cluster: 2 → 1 (integrated option). netd / NetdXPC / the
  `create_with_serialization` path can be deleted, eliminating the complex XPC blob distribution
  from ADR-0008.
- Shim processes are gone, shrinking the UDS socket / PID file / ready-file management (spawn
  boilerplate in `PodRuntimeImpl`).
- Aligns with apple/container's native model.

### Negative

- Lose ADR-0004's "per-pod OS process isolation" and "VM survives parent crash." pod-host
  becomes a SPOF (within the cluster).
- The semantics of `recoverPods` change on pod-host crash. Currently "reconnect to surviving
  shims"; in the integrated option, VMs share pod-host's fate on crash, so recovery after crash
  means restarting VMs from scratch (requires redesign).
- As a single process hosts many VMs, memory / EventLoop / graceful shutdown time scale with
  pod count. The SIGTERM → all-stopped → released window design is a new risk.
- Porting `Exec` bidi streaming to an in-process API is heavy (hybrid loopback option permitted).

### Verification gates (definition of Done)

1. **Measurement spike (`spike-m23-vmnet-census`)** — **Achieved (2026-06-20,
   `docs/spikes/07-m23-vmnet-census.md`)**.
   Concurrent `vmnet_network_create` limit = **32**, shared 1 ref across **3 VMs** with all
   VMs started, ping PASS, reservations = **1**; in-process deserialize reservation consumption
   = **0**. Quantitatively confirmed that the integrated option satisfies 2 simultaneous clusters.
2. **2-cluster simultaneous startup e2e** (remaining): create dev/test clusters simultaneously;
   both control planes become Ready; `kubectl --context kanata-<name> get nodes/pods -A` returns
   correctly for both; no `vmnet 1001` (exhaustion) errors.
3. **Reboot-free regression** (remaining): `create → delete → create` can run consecutively
   without a reboot (M22 regression confirmation).
4. **Existing e2e green** (remaining): M12–M22 (including control plane startup and
   cm/scheduler Running).

## Alternatives

### Option B: create a separate new pod-host process and keep netd

Introduce pod-host as a new process, with netd continuing to own the network via
`vmnet_network_create`, and pod-host deserializing it via `create_with_serialization` to host
VMs.

- Advantage: netd / NetdXPC / ADR-0008 assets can be kept as-is; migration is smaller.
- Disadvantage: one `create_with_serialization` reservation remains, so reservations per cluster
  = **2** (netd + pod-host). That is twice the integrated option, halving the maximum
  simultaneous cluster count. Inferior to the integrated option for this task's primary goal
  (minimizing reservations).
- Kept as a fallback if the implementation cost of the integrated option (re-wiring for netd
  abolition) proves unacceptable. **Leaning toward rejection.**

### Status quo (1 pod = 1 shim)

- Rejected. `K * (7+N)` reservation consumption hits the vmnet limit with multi-cluster
  (the motivation for this ADR itself).
