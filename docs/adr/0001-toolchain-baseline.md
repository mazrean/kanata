# ADR-0001 — Toolchain Baseline: macOS 26 / Xcode 26 / Swift 6.2

- Status: Accepted
- Date: 2026-06-12
- Deciders: mazrean

## Context

kanata depends on the `apple/containerization` framework (0.33.4). An API survey (`docs/spikes/00-api-survey.md` §1.1) revealed the following:

- containerization requires `swift-tools-version 6.2` in every tag since 0.2.0; there is no tag that supports Swift 6.1
- vmnet-family APIs (e.g. `VmnetNetwork`) carry `@available(macOS 26)` annotations
- The containerization README explicitly states **macOS 26 + Xcode 26** as required environments
- The `.swift-version` file is set to 6.3.0 (for vminitd cross-compilation), but building the kanata main binary requires Swift 6.2 or later

mise is used to pin non-Swift tool versions (kind / kubectl / protoc) per project, eliminating discrepancies across developer environments.

## Decision

- **Required build environment**: macOS 26 or later + Xcode 26 or later (Apple Silicon)
  - **Alternative**: **CLT 26.5** (Swift 6.3.2 + macOS 26 SDK) can be used in place of the Xcode 26 app for building and running tests. Switch with `DEVELOPER_DIR=/Library/Developer/CommandLineTools`. The Makefile sets this as the default via `export DEVELOPER_DIR ?= /Library/Developer/CommandLineTools`
  - When both CLT and Xcode are installed, `sudo xcode-select -s /Library/Developer/CommandLineTools` is not needed. Switching via the `DEVELOPER_DIR` environment variable is sufficient
- **Swift version**: 6.2 or later (`swift-tools-version: 6.2`, `platforms: [.macOS("26.0")]`)
  - CLT 26.5 ships Swift 6.3.2, which satisfies the 6.2+ requirement
- **containerization**: pinned with `.exact("0.33.4")`. Because this is an experimental API, even minor version bumps may introduce breaking changes
- **Non-Swift tool management**: via mise (see `.mise.toml`). kind 0.32.0 / kubectl 1.36.1 / protoc 31

## Consequences

- Xcode 26 app or CLT 26.5 must be installed. CI runners can use macOS 26 + CLT 26.5
- `swift build` will fail on Swift 6.1 environments (toolchain requirement not met)
- The swift-testing framework (`Testing.framework`) exists under `/Library/Developer/CommandLineTools/Library/Developer/Frameworks/` on CLT 26.5, but setting the runtime rpath is required. `swift test` needs `-Xswiftc -F... -Xlinker -rpath -Xlinker ...` flags (see `SWIFT_TESTING_FLAGS` variable in the Makefile)
- Bumping the containerization version involves a corresponding change to the vminit OCI image tag, so it must be treated as intentional work (see ADR-0002)
