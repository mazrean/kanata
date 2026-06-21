# ADR-0004 — kanata-pod-shim: Shim Process per Pod with UDS gRPC IPC

- Status: Accepted
- Date: 2026-06-12
- Deciders: mazrean

## Context

`containerization`'s `VZVirtualMachine` lives in the address space of the process that created it. To keep managed VMs alive across kanata (main daemon) crashes or restarts, the VMs must reside in a separate process (shim).

The S4 spike (`docs/spikes/04-shim-liveness.md`) proved the following:

- **T4**: the shim process and VM survive even after the parent exits with `exit(0)`
- **T5**: the shim process and VM survive even after the parent receives `kill -9`
- A new parent process connects to the same UDS socket and calls the `Status` RPC; `vmState=running` and an unchanged `bootTime` confirm the same VM instance is still alive
- `ping <VM IP>` succeeds consistently before and after parent death — network connectivity is maintained because the shim owns the VmnetNetwork

On macOS, child processes are not automatically killed when the parent exits (orphaned processes are adopted by init). Regardless of whether `setsid()` succeeds, the shim does not die with its parent.

## Decision

### Adopted: Shim Process Model

Spawn one shim process (`kanata-pod-shim`) per Pod. The shim owns the lifecycle of the VZVirtualMachine, VmnetNetwork, and all containers.

### IPC: grpc-swift-2 + UDS gRPC

- grpc-swift-2 (2.4.1) + `GRPCNIOTransportHTTP2` `.unixDomainSocket(path:)`
- `KanataShimAPI` proto (PodShim service): `Status`, `StopVM` implemented in M0/M1
- `Exec` RPC deferred to M1 (to be implemented in combination with `vsock` + vminitd `CreateProcess`)

### Spawn Discipline

- M1 uses `posix_spawn + POSIX_SPAWN_SETSID` (M0 spike used `Foundation.Process`)
- On macOS, `setsid()` may return `-1` (i.e., the process is already a group leader), but the S4 proof shows shim liveness does not depend on this

### Socket Path and PID File

- Socket: `/tmp/kanata-shim-<pod-uid>.sock` (finalized in M1)
- PID file: `/tmp/kanata-shim-<pod-uid>.pid` (used for orphan detection)
- `bootTime`: Unix timestamp recorded immediately after `LinuxPod.create()` + `startContainer()` completes (used to identify the same VM instance after a kanata restart)

### Orphan Policy (proven in T6)

On kanata startup, clean up orphans in this order:

1. Read the PID file and check whether the process is alive (`kill(pid, 0)`)
2. If dead, delete the socket and PID file
3. Spawn a new shim at the same path

### Proto Codegen

In M0, `KanataShimAPI` is hand-written (spike approved). Starting M1, replace with codegen via `protoc-gen-swift` + `protoc-gen-grpc-swift-2`.

## Consequences

- Pod VMs continue running across kanata crashes/restarts — after restart, kanata reconnects to the same UDS and resumes management
- The shim owns the VmnetNetwork; kanata accesses the network through the shim
- **Resolved (2026-06-13): cross-process VmnetNetwork sharing** — S5 spike S5-4 proved VM-to-VM ping 5/5 PASS using `vmnet_network_configuration_disable_dhcp` + direct raw `xpc_object_t` passthrough. ADR-0008 establishes the network-owner process + raw xpc_object_t distribution design. (`docs/adr/0008-network-ownership.md`, `docs/spikes/05-cross-process-vmnet.md`)
- `Exec` RPC is implemented in M1 — not done through the shim in M0
- Shim process count scales linearly with Pod count, so process startup cost and socket count scale proportionally

## Proof Data

Full S4 spike test results: `docs/spikes/04-shim-liveness.md`

| Test | Description | Result |
|---|---|---|
| T4 | parent clean exit → shim+VM survives → new parent reconnects + bootTime unchanged + ping ok | PASS |
| T5 | parent SIGKILL → shim+VM survives → new parent reconnects + bootTime unchanged + ping ok | PASS |
| T6 | orphan (dead shim) cleanup + respawn at same socket | PASS |
