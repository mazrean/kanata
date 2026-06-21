# ADR-0007 — Spike Code and Report Conventions

- Status: Accepted
- Date: 2026-06-12
- Deciders: mazrean

## Context

M0 uses experimental code (spikes) to resolve unknowns that determine whether the design succeeds (LinuxPod multi-container / WebSocket exec passthrough / vmnet routing / shim process liveness). Rules for managing spike code and its outputs in a consistent format are needed.

## Decision

### Code Layout

- Spike executable targets live under `Sources/spikes/<name>/`
- Utilities shared across spikes are collected in `Sources/spikes/SpikeSupport/` and depended on by individual targets
- Target names in `Package.swift` follow the format `spike-s<N>-<slug>` (e.g. `spike-s3-exec-server`)
- **Spike code must be deleted after the corresponding ADR is Accepted**. The deletion PR must reference the relevant ADR number

### Report Format

Spike results are recorded in `docs/spikes/NN-<name>.md`. Required sections:

1. **GO / NO-GO verdict** — whether success conditions were met and why
2. **Measurements** — quantitative data such as boot time, RTT, memory footprint
3. **Reproduction steps** — command sequence from `make spike-sN` to result verification
4. **Open items** — newly discovered unknowns with a reference to the next spike number or milestone

### Result Table Convention

**Result tables (GO/NO-GO verdict tables, test matrices, etc.) must record only executed facts.**

- Record the actual command and its output (stdout/stderr)
- Explicitly state the exit code from kubectl and similar tools
- Do not mark unexecuted items with checkmarks or `PASS`
- Estimates, logical inferences, and "probably works" statements must be labeled "unverified"
- "Can be confirmed by re-running" is not an acceptable result — run it first, then record it

This convention applies to all spike reports (retroactively).

### Makefile Targets

Each spike has a `make spike-s<N>` target. GO (0) / NO-GO (non-zero) is expressed via exit code so CI can gate on it.

## Consequences

- Spike targets accumulate in `Package.swift` and increase the `swift build` scope, but the deletion convention keeps things clean after M0 completes
- `SpikeSupport` must not depend on production code (reverse dependency from production code → spikes is prohibited)
