# Contribution Guide

## Everyday PR Workflow

### 1. Branch

Branch from `main`. The observed naming patterns in the repo are:

- `m<N>-<kebab-case-description>` — the historical convention (e.g., `m18-coredns-staticpod`)
- `feat/<kebab-case-description>` — for self-contained feature work (e.g., `feat/overlay-ecmp`)
- `fix/<kebab-case-description>` — for bug fixes (e.g., `fix/bootout-output-suppress`)
- `cleanup/<kebab-case-description>` — for housekeeping / dead-code removal

Use whichever pattern fits. The milestone-prefix style is still common in this repo but is not required.

### 2. Build and Test

See [Build and Test](./build-and-test.md) and [Getting Started](./getting-started.md) for the full build setup. The short version:

```bash
make build    # builds and signs all binaries
make test     # runs unit + integration tests
```

Run `make test` rather than `swift test` directly — the Makefile handles the `DEVELOPER_DIR` and `Testing.framework` path automatically.

### 3. Commit Messages

Recent commits in this repo follow [Conventional Commits](https://www.conventionalcommits.org/) style. Verified from `git log`:

```
docs: rewrite user documentation for clarity and accuracy
fix(poststart): ensure restartCount reaches apiserver and restart is not skipped
fix(qa): StatefulSet DNS, postStart re-run, ConfigMap volume sync
fix(metrics): filter collectMetrics by node to prevent duplicate pod points
fix(proxy): replace per-connection exec tunnel with persistent mux session
```

Format: `<type>(<scope>): <short description>`

- **type** — `feat`, `fix`, `docs`, `test`, `build`, `cleanup`, `refactor`, `i18n`, `chore`, etc.
- **scope** — optional; name the subsystem (e.g., `launchd`, `user`, `src`)
- **description** — imperative, lowercase, no trailing period
- Append `(ADR-XXXX)` in the body or subject when the commit implements or references a specific ADR

Older commits used `M<N>: <description>` (milestone-prefix style). Either form is understood by the team, but new commits should prefer the Conventional Commits style.

### 4. Pull Request

Open a PR against `main`. In the description:

- Summarise what changed and why
- Reference any related ADR (e.g., `Implements ADR-0024`)
- Reference any spike report that informed the change (e.g., `See docs/spikes/`)
- List manual verification steps if the change touches networking, VM lifecycle, or control-plane startup

---

## Toolchain Notes

Full setup instructions are in [Build and Test](./build-and-test.md). The quick facts:

### Xcode / CLT

- **Reference toolchain:** Xcode 26.5 with Swift 6.3 (minimum floor: Swift 6.2)
  - The Makefile enforces Swift 6.2+ (`check-toolchain` target will error if the requirement is not met)
  - The comment at the top of `Makefile` reads "Xcode 26.5 (Swift 6.3 + macOS 26 SDK + Testing.framework)"
- **CLT-only alternative:** CLT 26.5 works; pass `DEVELOPER_DIR=/Library/Developer/CommandLineTools` as an environment variable. `make test` handles the `Testing.framework` search path automatically when `DEVELOPER_DIR` is set.
- In environments with multiple Xcode installs, select explicitly:

  ```bash
  sudo xcode-select -s /Applications/Xcode26.app
  ```

### mise

Tool versions are pinned in `.mise.toml`. `make bootstrap` runs `mise install` automatically.

| Tool    | Version |
|---------|---------|
| kind    | 0.32.0  |
| kubectl | 1.36.1  |
| protoc  | 31.0    |
| go      | 1.26.4  |

### Code Signing

Only two binaries require VM entitlements (`signing/vm.entitlements`):

- `kanata`
- `spike-m23-vmnet-census`

These are listed in the `VM_BINARIES` variable in `Makefile`. `make build` calls `make sign` automatically, so you do not need to invoke signing manually.

### Release CI

The tag-driven release workflow (`.github/workflows/release.yml`) requires a **self-hosted macOS 26 ARM64 + Docker Desktop** runner. GitHub-hosted runners do not support macOS 26 or Docker and cannot run this workflow.

---

## ADR Process

Significant architectural decisions are recorded as Architecture Decision Records (ADRs) in `docs/adr/`.

### Writing an ADR

Template: `docs/adr/template.md`

```markdown
# ADR-NNNN — Title

- Status: Draft / Accepted / Deprecated / Superseded by ADR-XXXX
- Date: YYYY-MM-DD
- Deciders: (owner / approver)

## Context

Background, constraints, and problem statement for the decision.

## Decision

The chosen approach and its rationale.

## Consequences

Effects, trade-offs, and future constraints introduced by this decision.
```

### Numbering

Number sequentially after the highest existing ADR (currently **ADR-0027**). **Note:** ADR numbers 0018, 0019, and 0020 were never assigned — the sequence jumps directly from 0017 to 0021. This is intentional; do not create files for 0018–0020.

File name format: `NNNN-<kebab-case-title>.md`

### Acceptance Flow

1. New ADRs start with `Status: Draft`
2. Update to `Accepted` after implementation, spike verification (if applicable), and review
3. When a decision is reversed or replaced, update the old ADR to `Superseded by ADR-XXXX` and create a new ADR
4. Deprecated decisions (abandoned without replacement) use `Status: Deprecated`

---

## Spike / Experimental Code Conventions

Spikes are short-lived experiments that inform an ADR decision. This process is governed by ADR-0007 and is relatively rare.

### Code Placement

- Spike executable targets live under `Sources/spikes/<name>/`
- Utilities shared across spikes go in `Sources/spikes/SpikeSupport/`; each spike target may depend on it
- `Package.swift` target names follow the format `spike-<identifier>` (e.g., `spike-two-shim`, `spike-m23-vmnet-census`)
- `SpikeSupport` must not depend on production code (no reverse dependency from production targets into spikes)
- Spike code is deleted after its governing ADR is Accepted; the deletion PR must reference the ADR number

### Spike Report

Record results in `docs/spikes/NN-<name>.md`. Required sections:

1. **GO / NO-GO verdict** — whether the success condition was met and why
2. **Measurements** — quantitative data (boot time, RTT, memory, etc.)
3. **Reproduction steps** — command sequence from `make spike-sN` to result verification
4. **Open questions** — newly identified unknowns and pointers to the next step

Only record what was actually executed. Label unexecuted items, estimates, or "probably works" conclusions as "unverified."

### Makefile Target

Each spike exposes a dedicated `make` target (e.g., `make spike-m23-census-build`). Exit code 0 signals GO; non-zero signals NO-GO.

---

## Related Documents

- [Build and Test](./build-and-test.md)
- [Architecture](./architecture.md)
- [Module Map](./modules.md)
- [Glossary](./glossary.md)
- ADR list: `docs/adr/`
