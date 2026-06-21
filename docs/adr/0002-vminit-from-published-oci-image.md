# ADR-0002 — vminitd initfs Generated from Published OCI Image

- Status: Accepted
- Date: 2026-06-12
- Deciders: mazrean

## Context

kanata Pod VMs require an initfs (ext4 image) containing vminitd (the in-guest control plane) at startup. There are two ways to produce the initfs:

1. **Cross-compile with Static Linux SDK**: build linux/arm64 from the apple/containerization source
2. **Use published OCI image**: use the image Apple publishes at `ghcr.io/apple/containerization/vminit` and convert it via `InitImage.initBlock(at:for:)`

The API survey (`docs/spikes/00-api-survey.md` §1.2) confirmed that `ghcr.io/apple/containerization/vminit:0.33.4` (linux/arm64) is publicly available.

## Decision

**Generate vminitd initfs from the published OCI image** (using `InitImage.initBlock(at:for:) -> Mount`).

- Developers are not required to set up the Static Linux SDK (multi-GB download + cross-toolchain configuration)
- **The vminit OCI image tag must always match the containerization package version** (the vminitd gRPC API is coupled to the package; a version mismatch causes startup failures)
- Current pin: `vminit:0.33.4` = containerization `0.33.4`

## Consequences

- When bumping the containerization version, the vminit image tag must be updated at the same time
- Network access to the OCI registry (`ghcr.io`) is required at `make bootstrap` time
- If Apple removes or unpublishes the image, fall back to option 1 (cross-compile)
