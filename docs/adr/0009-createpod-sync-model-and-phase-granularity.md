# ADR-0009 — CreatePod Sync Model, init Phase Granularity, and virtiofs per-container readOnly Deferral

- Status: Accepted
- Date: 2026-06-13
- Deciders: team-lead, vm-track

## Context

The `kanata-pod-shim` `CreatePod` RPC uses a synchronous model:

1. init containers are executed in sequence; the next one does not start until each init exits with code 0
2. After all inits complete, all main containers are started
3. `CreatePodResponse` is returned once the main containers have started

This design guarantees that when the caller of `startPod` (`PodRuntimeImpl`) receives the response, "init ordering is satisfied and main containers are running."

**Lost visibility**: the Kubernetes `PodInitializing` phase and `Init:0/N` intermediate states during init execution are not propagated to the control plane. From kanata's perspective, the Pod transitions `Pending → Running` and the fine-grained state during init is missing.

**Behavior on init failure**: for a Pod with `restartPolicy: Never`, if an init container exits with a non-zero code, the shim returns the CreatePod RPC with an error. `PodController` then calls `failPod` and the Pod transitions to the `Failed` phase. This matches K8s spec (with `restartPolicy: Never`, init failure = no retry + Pod Failed). Backoff retry is needed for `OnFailure` / `Always`, which belongs to M6 restartPolicy scope.

**Timeout risk**: if OCI images for init + main containers are being pulled for the first time, the CreatePod RPC may exceed the current 300 s timeout. e2e tests avoid this by pre-pulling images (warm cache).

## Decision

The synchronous CreatePod model is kept in M3. Init ordering correctness is guaranteed by the `waitContainer` sequence inside the shim and satisfies the M3 acceptance criteria (init completes before app starts). Fine-grained `PodInitializing` / `Init:N` phase display is not implemented.

Behavior on init failure is also left as-is: with `restartPolicy: Never`, "one failure → Pod Failed" is the correct K8s behavior.

## Consequences

**Known constraints**:
- During init execution, `kubectl get pod` shows the phase as `Pending`. There is no `Init:0/1` intermediate display.
- Pods involving a first-time image pull risk exceeding the CreatePod timeout (300 s). e2e tests avoid this by pre-pulling, but for production use consider extending the shim-side timeout or migrating to an async model.
- **per-container readOnly is not enforced in-guest**: a virtiofs device is created once per hostPath with a shared ro/rw setting. The shim determines device ro/rw by a union-rw rule across all containers (if any container mounts rw, the device is rw). As a result, a container with `readOnly: true` can technically write if another container mounts the same volume rw. Volumes consumed by a single container (e.g. ConfigMap / Secret, where all containers mount ro) are correctly ro. In-guest per-container ro enforcement (adding the ro option to bind mounts) will be addressed in a future milestone.

**Future re-evaluation triggers**:
- M6 restartPolicy (OnFailure / Always): init backoff retry will be needed, which may become awkward with the sync model. Consider migrating to async CreatePod + streaming status.
- M6 probes (liveness / readiness / startup): as status fidelity increases, fine-grained phase during init execution may be required.
- Large images (multi-GB) on first pull: address when the timeout problem becomes apparent.
