# Contribution Guide

## ADR Process

Significant architectural decisions are recorded as ADRs (Architecture Decision Records) in `docs/adr/`.

### Writing an ADR

Template: `docs/adr/template.md`

```markdown
# ADR-NNNN — Title

- Status: Draft / Accepted / Deprecated / Superseded by ADR-XXXX
- Date: YYYY-MM-DD
- Deciders: (assignees / approvers)

## Context

Background, constraints, and problem statement for the decision.

## Decision

The chosen option and its rationale.

## Consequences

Effects, trade-offs, and future constraints introduced by the decision.
```

### Numbering and Acceptance Flow

1. Number sequentially after the highest existing ADR (e.g., if the current maximum is `0016`, the next is `0017`)
2. New ADRs start with Status `Draft`
3. Update to `Accepted` after implementation, spike verification, and review
4. When overriding an existing decision, update the old ADR to `Superseded by ADR-XXXX` and create a new one
5. File name: `NNNN-<kebab-case-title>.md`

---

## Spike / Experimental Code Conventions

Based on ADR-0007.

### Code Placement

- Spike executable targets go under `Sources/spikes/<name>/`
- Utilities shared across spikes go in `Sources/spikes/SpikeSupport/`; each target depends on it
- `Package.swift` target names follow the format `spike-s<N>-<slug>` (e.g., `spike-s3-exec-server`)
- Spike code is deleted after its corresponding ADR is Accepted; the deletion PR must reference the ADR number
- `SpikeSupport` must not depend on production code (reverse dependency from production code to spikes is prohibited)

### Spike Report Format

Record spike results in `docs/spikes/NN-<name>.md`. Required sections:

1. **GO / NO-GO verdict** — whether the success condition was met and why
2. **Measurements** — quantitative data such as boot time, RTT, and memory footprint
3. **Reproduction steps** — command sequence from `make spike-sN` to result verification
4. **Open questions** — newly identified unknowns and references to the next spike number or milestone

Only record facts that were actually executed. Do not mark unexecuted items as PASS. Label estimates, logical reasoning, or "probably works" conclusions as "unverified."

### Makefile Targets

Each spike has a target runnable via `make spike-s<N>`. Use exit code to signal GO (0) / NO-GO (non-zero).

---

## Branch and Commit Conventions

### Branch Naming

Looking at the git log, branches are cut per milestone:

```
m18-coredns-staticpod
```

Format: `m<N>-<kebab-case-description>`

### Commit Messages

Conventions observed in the actual git log:

```
M18: Relocate CoreDNS from GatewayVM container to static pod (ADR-0016)
M17: Embed CP static pod manifests in Resource Bundle — default materialize at startup
M16: Homebrew distribution (ADR-0015) — tap formula + release CI + versioning
M15: Strip in-container tool dependencies (sh/curl/nc/printf) — inject kanata-probe static binary
```

- Prefix with `M<N>:` for the milestone number
- Concisely describe what was done
- Append `(ADR-XXXX)` when a related ADR exists
- Use `—` to add supplementary notes
- Bug fixes may also use the `fix(<scope>):` format

---

## Toolchain Notes

### Xcode / CLT

The reference is Xcode 26 (Swift 6.3). CLT 26.5 also works, but requires the Testing.framework path to be specified explicitly when running `swift test`. The Makefile `test` target handles `DEVELOPER_DIR` automatically, so `make test` is more reliable than running `swift test` directly.

In environments with multiple Xcode versions, select explicitly with `xcode-select`:

```bash
sudo xcode-select -s /Applications/Xcode26.app
```

### mise

Versions of `kind`, `kubectl`, and `protoc` are pinned in `.mise.toml`. Running `make bootstrap` (which internally runs `mise install`) automatically installs the versions listed in `.mise.toml`.

| Tool | Version |
|---|---|
| kind | 0.32.0 |
| kubectl | 1.36.1 |
| protoc | 31.0 |

### Code Signing

Only `kanata` and `spike-m23-vmnet-census` require VM entitlements (managed via the `VM_BINARIES` variable in `Makefile`). `make build` automatically calls `make sign`, so you normally do not need to think about this. Signing configuration: `signing/vm.entitlements`

### Release CI

The tag-driven release workflow (`.github/workflows/release.yml`) requires a **self-hosted macOS 26 ARM64 + Docker Desktop** runner. GitHub-hosted runners do not support macOS 26 or Docker, so they cannot run this workflow.

---

## Related Documents

- [Build and Test](./build-and-test.md)
- [Architecture](./architecture.md)
- [Module Map](./modules.md)
- ADR list: `docs/adr/`
