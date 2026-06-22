# F-poststart — Pod lifecycle hooks (postStart / preStop)

Implements container lifecycle hooks, previously fully unimplemented (QA finding F-poststart).
Scope: **both** `postStart` and `preStop` — they share one execution engine and represent the
complete `lifecycle` surface. Handlers: `exec`, `httpGet`, `tcpSocket`, `sleep`.

The mechanism mirrors `ProbeRunner` (Sources/PodController/ProbeRunner.swift): hooks that touch the
network/container run via `ExecRunner.startExec` inside the pod VM netns, reusing the
`kanata-probe` binary for httpGet/tcpSocket. `sleep` is a host-side `Task.sleep`.

## Type facts (SwiftkubeModel, verified)

```
core.v1.Lifecycle        { postStart: LifecycleHandler?, preStop: LifecycleHandler?, stopSignal: String? }
core.v1.LifecycleHandler { exec: ExecAction?, httpGet: HTTPGetAction?, sleep: SleepAction?, tcpSocket: TCPSocketAction? }
core.v1.SleepAction      { seconds: Int64 }              // NOT Int32
core.v1.Container.lifecycle: Lifecycle?
```
`exec/httpGet/tcpSocket` are the SAME types `core.v1.Probe` uses. Access via `container.lifecycle?.postStart` etc.

## kubelet semantics (target 1.36)

- **postStart**: fires right after container create, concurrent with entrypoint. Container is NOT
  reported Running until the hook completes (blocking). On failure → emit `FailedPostStartHook`
  Warning event, kill container, apply `restartPolicy`. No kubelet-level timeout.
- **preStop**: fires before SIGTERM, blocking. The `terminationGracePeriodSeconds` countdown is the
  TOTAL budget for `preStop + SIGTERM`. If preStop overruns the budget kubelet grants a one-off +2s
  then SIGKILL. On failure → emit `FailedPreStopHook` Warning, terminate anyway (never blocks).
- **handlers**: exec(exit 0 = ok), httpGet(200–399 = ok), tcpSocket(connect = ok), sleep(always ok).
- Init containers (non-sidecar) do not support lifecycle; pod.spec.containers only.

## Design decisions (LEAD)

- **D-timeout(postStart)**: kubelet has none, but an unbounded block would wedge the reconcile loop
  (see fd-leak/wedge history). DELIBERATE DEVIATION: postStart gets a defensive ceiling of **120s**;
  on timeout treat as hook failure. Document in code.
- **D-restart**: on postStart failure, `restartPolicy == "Never"` → `failPod`; otherwise →
  `restarter?.restartContainer` (reboots the whole pod VM — ADR-0006 Case A; per-container restart
  does not exist). If `restarter` is nil, `failPod`.
- **D-block-Running**: run postStart awaited BEFORE `updatePodStatus(status)` so the pod is not
  reported Running/Ready until hooks finish.
- **D-preStop-budget**: total budget = gracePeriod. Run preStop hooks bounded by `gracePeriod` (+2s
  allowance), measure elapsed via `ContinuousClock`, then call `podRuntime.stopPod` with
  `remaining = max(1s, gracePeriod - elapsed)`. preStop failures are logged/evented, NEVER block.
- **D-multi-container**: postStart hooks run sequentially across containers; preStop hooks run
  concurrently (kubelet fires them ~simultaneously). Both bounded by their timeout.
- **D-fd-safety**: the exec path MUST `await session.cancel()` on every exit path (success, failure,
  timeout, cancellation). fd leaks here previously wedged whole clusters. Mirror
  `ProbeRunner.executeExecProbe`'s withTaskGroup + `await session.cancel()`.
- **D-separation**: `LifecycleRunner` is PURE (no event emission, no apiserver). It returns results;
  `PodController` owns event emission + restart/fail decisions. Keeps it unit-testable without
  event mocks.

## Contract (FIXED — all implementers code to this)

New file: `Sources/PodController/LifecycleRunner.swift`, module `PodController`.

```swift
/// One lifecycle hook handler, converted from core.v1.LifecycleHandler.
enum LifecycleHook: Sendable {
    case exec(command: [String])
    case httpGet(host: String, port: Int, path: String, scheme: String, headers: [(String, String)])
    case tcpSocket(host: String, port: Int)
    case sleep(seconds: Int)

    /// nil if no recognized/non-empty handler. Precedence exec > httpGet > tcpSocket > sleep.
    static func from(_ h: core.v1.LifecycleHandler, podIP: String, containerPort: Int?) -> LifecycleHook?
}

/// Executes lifecycle hooks for a pod's containers. Pure: no events, no apiserver writes.
struct LifecycleRunner: Sendable {
    let execRunner: any ExecRunner
    let logger: Logger

    init(execRunner: any ExecRunner, logger: Logger)

    /// Runs each container's postStart hook sequentially, awaited (blocking).
    /// Returns the first failure (container name + human message) for FailedPostStartHook,
    /// or nil if all hooks succeeded / none defined.
    /// Each hook bounded by a 120s defensive ceiling.
    func runPostStart(pod: core.v1.Pod, podUID: String, podIP: String)
        async -> (container: String, message: String)?

    /// Runs each container's preStop hook concurrently, bounded by `budget` (+2s allowance).
    /// Best-effort: returns per-container failures for FailedPreStopHook events.
    /// Returns (failures, elapsed) so the caller can compute remaining stopPod budget.
    func runPreStop(pod: core.v1.Pod, podUID: String, podIP: String, budget: Duration)
        async -> (failures: [(container: String, message: String)], elapsed: Duration)

    /// Executes one hook. true on success.
    /// exec/httpGet/tcpSocket → ExecRunner.startExec into the container (exit 0 = ok).
    /// sleep → host-side Task.sleep (clamped to `timeout` if set), always true.
    /// `timeout` nil = wait indefinitely (caller must not pass nil for postStart — uses 120s).
    /// MUST await session.cancel() on every exit path.
    func executeHook(_ hook: LifecycleHook, podUID: String, containerName: String, timeout: Duration?)
        async -> Bool
}
```

Reuse (do NOT modify ProbeRunner): `ProbeRunner.httpGetProbeCommand(...)`,
`ProbeRunner.tcpSocketProbeCommand(...)`, `ProbeRunner.kanataProbePath` are `static` + module-internal
— call them directly from LifecycleRunner for httpGet/tcpSocket command arrays.

## Wiring (PodController.swift)

- **postStart** — in `startPod`, after the three success `emitEvent` Tasks (~L596-598) and BEFORE
  `try await updatePodStatus(pod:runtimeStatus:status)` (~L599):
  ```
  if let runner = execRunner, let usablePodIP = status.podIP {
      let lc = LifecycleRunner(execRunner: runner, logger: logger)
      if let fail = await lc.runPostStart(pod: pod, podUID: uid, podIP: usablePodIP) {
          try? await emitEvent(pod: pod, reason: "FailedPostStartHook",
                               message: "Exec lifecycle hook for container \(fail.container) failed: \(fail.message)",
                               eventType: "Warning")
          let policy = pod.spec?.restartPolicy ?? "Always"
          if policy == "Never" || restarter == nil {
              try await failPod(pod: pod, reason: "PostStartHookError")
          } else {
              await restarter?.restartContainer(podUID: uid, containerName: fail.container)
          }
          return
      }
  }
  try await updatePodStatus(pod: pod, runtimeStatus: status)
  // existing startProbes block follows
  ```
- **preStop** — in `stopPodGracefully`, after the `"Killing"` emitEvent (~L747) and BEFORE
  `try await podRuntime.stopPod(uid:gracePeriod:)` (~L749):
  ```
  var stopBudget = gracePeriod
  if let runner = execRunner, hasAnyPreStop(pod) {
      let podIP = (try? await podRuntime.getPodStatus(uid: uid))?.podIP ?? ""
      let lc = LifecycleRunner(execRunner: runner, logger: logger)
      let (failures, elapsed) = await lc.runPreStop(pod: pod, podUID: uid, podIP: podIP, budget: gracePeriod)
      for f in failures {
          try? await emitEvent(pod: pod, reason: "FailedPreStopHook",
                               message: "Exec lifecycle hook for container \(f.container) failed: \(f.message)",
                               eventType: "Warning")
      }
      stopBudget = max(.seconds(1), gracePeriod - elapsed)
  }
  try await podRuntime.stopPod(uid: uid, gracePeriod: stopBudget)
  ```
  (Add a small private `hasAnyPreStop(_:)` helper, or just always construct the runner — runPreStop
  is a no-op when no preStop hooks exist. Prefer the no-op path to keep wiring tiny.)

## Tests (Tests/PodControllerTests/LifecycleRunnerTests.swift)

swift-testing (`import Testing`, `@Suite`/`@Test`). Reuse `FakeExecRunner` / `FakeExecSession` style
from `ProbeRunnerTests.swift` (controllable exit codes; AsyncStream yields `.exitCode` then finish).
If those fakes are file-private in ProbeRunnerTests, copy minimal versions into the new test file.
Cover: postStart exec exit0→nil(success); exit1→returns failure; sleep handler→success w/o exec;
preStop exec called + failures surfaced; timeout path (session never yields → bounded false);
httpGet/tcpSocket build correct kanata-probe command (assert via FakeExecRunner captured params);
multi-container postStart runs all; pod with no lifecycle → no exec calls.
Run: `swift test --filter LifecycleRunner $(SWIFT_TESTING_FLAGS)`.
