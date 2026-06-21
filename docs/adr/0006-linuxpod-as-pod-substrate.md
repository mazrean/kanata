# ADR-0006 — Adopting LinuxPod as the Pod Substrate + Container Restart Strategy

- Status: Accepted
- Date: 2026-06-12
- Deciders: mazrean

## Context

kanata runs each Kubernetes Pod as a Linux VM on macOS. The S1 spike (`docs/spikes/01-linuxpod.md`) validated whether to adopt `LinuxPod` from `containerization` 0.33.4 as the VM runtime.

### S1 Validation Results (GO with conditions)

| Test | Result |
|---|---|
| Net ns sharing (`shareProcessNamespace=true`) | PASS |
| PID ns sharing | PASS |
| cgroup v2 limit enforcement | PASS |
| **Individual container restart** (`stopContainer → startContainer`) | **FAIL** |
| Phase 2: vmnet curl (entitlement only, no root) | PASS |

After `stopContainer`, the container state does not transition to `created` —  
**LinuxPod has no API to implement `restartPolicy` at the per-container level**.

VM boot time: 333 ms (M3 Mac, within the 1 s target).

### Two Container Restart Options

**Alternative A: Restart the entire Pod VM**
- When any container dies, restart the whole Pod (VM)
- Low implementation cost. Downside: other containers in the same Pod are also restarted
- K8s spec deviation: the spec calls for per-container restart, but single-container Pods show no practical difference

**Alternative B: Directly call vminitd gRPC `CreateProcess`**
- Call `SandboxContext.CreateProcess` RPC on `vsock port 1024`
- Requires a custom container state machine that bypasses `LinuxPod`
- Can implement per-container `restartPolicy`, but at high implementation cost
- Note: the rootfs block device remains mounted at `/run/container/<id>/rootfs` in the guest after `stopContainer`, so specifying a new container id + existing rootfs path in the OCI Spec may eliminate the need for a full LinuxPod bypass

## Decision

### Adopt LinuxPod as the Pod Substrate

Adopt `LinuxPod` from `containerization` 0.33.4 as kanata's Pod substrate. Net ns sharing, cgroup v2, and vmnet (entitlement only) all work.

### Container Restart Strategy: Alternative A (VM Restart) — Final Decision

**Alternative A (restart the entire Pod VM)** is adopted as kanata's permanent restart strategy.

A feasibility review of Alternative B against `LinuxPod.swift` source in M6 (2026-06-13) concluded that **Alternative B is not viable**:

- `LinuxPod.execInContainer` guards on `container.state == .started`  
  (`.build/index-build/checkouts/containerization/Sources/Containerization/LinuxPod.swift:1051`)
- `LinuxPod.startContainer` only accepts `container.state == .created` (line 724)
- The container state machine follows `.registered → .created → .started → .stopped` with no reverse-transition API
- There is no way to invoke CreateProcess on a stopped container, and lightweight restart reusing the existing rootfs is not achievable through the LinuxPod API

#### Advantages of Alternative A

- **Matches K8s semantics of "rootfs reset on container restart"**. VM restart re-unpacks the image and resets the container write layer. Alternative B (reusing the existing rootfs) would instead preserve the write layer, which violates K8s spec.
- Low implementation cost; `CrashLoopBackOff` / `restartCount` / `lastState` can be implemented accurately

#### Disadvantages and Constraints of Alternative A

- **In a multi-container Pod, one container's restart brings down all other containers**.  
  `restartCount` reflects restarts of the entire Pod rather than individual containers.  
  Single-container Pods (kanata's primary use case) show no practical difference from K8s spec.
- VM restart cost (~370 ms) becomes the minimum restart interval for `restartPolicy: Always`

## Consequences

- Per-container restart within a multi-container Pod is not supported (VM-level restart only)
- VM restart cost (~370 ms) is the minimum restart interval for `restartPolicy: Always`
- VM restart resets the rootfs, naturally satisfying K8s "write-layer reset on container restart" semantics
- The primary `LinuxPod` APIs must be tracked against `containerization` API changes  
  (currently pinned with `.exact("0.33.4")`)

## Proof Data

Full S1 spike test results: `docs/spikes/01-linuxpod.md`
