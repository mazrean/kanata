# M15: Removing Container Image Tool Dependencies (kanata-probe)

## Goal

The probe (httpGet/tcpSocket) and resolv.conf injection currently assume that
`sh` / `curl` / `wget` / `nc` / `printf` are bundled in the container image.
On distroless / scratch-based images, probes silently return false negatives and resolv.conf injection fails silently.

**Remove all dependencies on tools inside container images entirely.**

## Architecture Constraints (Investigated — Assumed Fixed)

- The shim is a **macOS host process**. `pod.execInContainer` follows this path:
  host shim → gRPC (UDS) → vsock → vminitd inside VM → execve inside container netns.
- Direct access from host to podIP is **not possible due to asymmetric routing in ADR-0005** → host-native probing is not possible.
- vminitd is an Apple-published OCI image (`vminit:0.33.4`) and **cannot be modified**.
- Therefore, the only way to establish a TCP connection inside the Pod netns is via `execInContainer`.
- All containers inside a Pod share the VM root netns (there is no pause container).
- The mechanism for mounting hostPaths into VMs via virtiofs (`Mount.share`) already exists
  (`KanataPodShim.swift:883-902`, PKI share from M13).

## Adopted Approach

**Inject a small static binary `kanata-probe` built by kanata into all Pod VMs via virtiofs,
and invoke it by absolute path via `execInContainer`.** No dependency on the container image's binaries or PATH.

- Language: **Go** (`CGO_ENABLED=0 GOOS=linux GOARCH=arm64`). Fully static ARM64 with no additional tools.
  net/http and net from the standard library handle http/tcp probes naturally. Startup in milliseconds.
- Both probing and resolv.conf writing are **subcommands of this single binary**.

## kanata-probe Binary Specification

A single multi-call binary. Returns results via exit code (0=success, non-zero=failure).

```
kanata-probe httpget --url <URL> --timeout <sec> [--insecure] [--header 'K: V']...
    HTTP/HTTPS GET. Exit 0 on status 200-399, exit 1 on anything else or connection failure.
    --insecure skips TLS verification (equivalent to kubelet behavior; applied for https).

kanata-probe tcp --host <H> --port <P> --timeout <sec>
    Exit 0 on successful TCP connect, exit 1 on failure or timeout.

kanata-probe writefile --path <PATH>
    Writes stdin content to <PATH> (for resolv.conf). Exit 0 on success.
    Creates parent directories; overwrites existing files.
```

- Arguments are passed directly to execve (no shell involved) → no quoting or escaping needed.
- Build: minimize size with `-ldflags '-s -w'`. Output is a single file.

## Injection Method

- Placement (host): place the build artifact at a fixed path (e.g., `.build/kanata-probe/kanata-probe`).
- The shim mounts the directory containing that binary as a **read-only virtiofs share** into all Pod VMs.
  - Destination example: `/run/kanata/bin/` (visible from each container's mnt ns).
  - Add one kanata-specific share alongside the existing `buildVolumeMounts` / `Mount.share`.
- Invoke by absolute path: `/run/kanata/bin/kanata-probe httpget ...`.

### Risk: Can a binary mounted via virtiofs be execve'd?

- The possibility of virtiofs mounts being noexec / how execute bits are handled **must be validated first in Phase 0**.
- Fallback options (in priority order) if this fails:
  1. Can exec be allowed via mount options?
  2. Bake the binary into initfs (vminit ext4)
  3. Inject into the lowerdir of the container rootfs overlay
- This spike is the prerequisite for everything else. **Resolve this first.**

## Swift-Side Changes

### `Sources/PodController/ProbeRunner.swift`
- Replace `httpGetProbeCommand` / `tcpSocketProbeCommand` from `sh -c ...` to
  `["/run/kanata/bin/kanata-probe", "httpget"/"tcp", ...]`.
- The `shSingleQuote` helper is no longer needed (direct execve).
- Constant-ize the binary absolute path (must match injection destination).

### `Sources/kanata-pod-shim/KanataPodShim.swift`
- Replace `injectResolvConf` (904-942) from `sh -c "printf ... > /etc/resolv.conf"` to
  `["/run/kanata/bin/kanata-probe", "writefile", "--path", "/etc/resolv.conf"]`
  with content piped to stdin.
- Add kanata-probe virtiofs share injection to the VM construction / container mount construction.

## Build / Distribution

- Create a new Go module for `kanata-probe` (outside the Swift Package, e.g., `tools/kanata-probe/`).
- Add a static ARM64 build target to the Makefile. Wire it as a dependency of the main kanata build.
- Adjust artifact path and `.gitignore`.

## Verification (e2e)

- Using **distroless / scratch-based** Pods (no sh/curl/nc/printf):
  - httpGet probe / tcpSocket probe PASS.
  - resolv.conf injection succeeds (content appears in `/etc/resolv.conf` inside the container).
- Existing probe e2e tests do not regress.

## Team Breakdown (5 / all implementation by Sonnet)

- **P0-spike (inject owner)**: Spike to validate execve of a virtiofs-mounted binary (highest priority).
- **probe-bin**: kanata-probe Go binary implementation + Makefile static ARM64 build.
- **shim-inject**: Shim-side virtiofs injection wiring + injectResolvConf replacement.
- **probe-rewrite**: Replace http/tcp command generation in ProbeRunner.swift.
- **e2e**: distroless/scratch validation e2e + tests + regression confirmation.

### Phases
- Phase 0: execve feasibility spike (eliminate prerequisite risk) + minimal probe-bin in parallel.
- Phase 1: After validation, parallel implementation (probe-bin complete / shim-inject / probe-rewrite).
- Phase 2: Wire together, full build, e2e.
