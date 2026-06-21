# ADR-0015 — Homebrew Distribution Architecture

- Status: Superseded by [ADR-0021](./0021-multi-cluster.md)
- Date: 2026-06-18
- Deciders: mazrean

> **[Superseded by ADR-0021]**
> In M19/M20, `post_install` automatically bootstrapped launchd services for the singleton cluster
> (`io.kanata.kanata`, `io.kanata.netd`) upon `brew install` completion.
> ADR-0021 (multi-cluster support) removes this auto-start behavior.
> `brew install` now only places binaries, kernel, and libraries;
> clusters are created explicitly via `kanata create cluster <name>`.
> plist generation and launchd registration also happen per-cluster at cluster creation time.
> See [ADR-0021](./0021-multi-cluster.md) for details.

## Context

kanata is a K8s node agent exclusive to macOS 26 / Apple Silicon, with the following characteristics:

- Requires root privileges (vmnet entitlement) due to vmnet framework usage
- Runs as a persistent launchd user agent
- Must be signed (`signing/vm.entitlements` — `com.apple.security.virtualization`)
- Has multiple runtime dependencies (standard kernel, NAT kernel, gw OCI image, kanata-probe)

The goal is to complete the entire setup with a single `brew install` command.

### Runtime Dependency Breakdown

| Artifact | Build method | Approximate size |
|---|---|---|
| kanata, kanata-pod-shim, kanata-netd | swift build + codesign | Tens of MB |
| Standard kernel (vmlinux) | Extracted from kata 3.17.0 tar.xz | ~50 MB (extracted) |
| NAT kernel (vmlinux) | Docker build from linux-6.18.5 source | ~20–30 MB |
| gw OCI image (OCI layout directory) | docker buildx + OCI tar | ~10–20 MB |
| kanata-probe | CGO_ENABLED=0 Go static binary (ARM64 Linux) | < 5 MB |

## Decision

### 1. Release Tarball Layout and Archive Name

Archive name:

```
kanata-<version>-arm64-macos.tar.gz
```

Example: `kanata-v0.1.0-arm64-macos.tar.gz`

Directory structure inside the tarball:

```
kanata-<version>/
├── bin/
│   ├── kanata                  # signed (vm.entitlements)
│   ├── kanata-pod-shim         # signed (vm.entitlements)
│   └── kanata-netd             # signed (vm.entitlements)
├── kernel/
│   └── vmlinux                 # standard kata kernel (bundled in tarball)
├── nat-kernel/
│   └── vmlinux                 # NAT kernel (CI build, bundled in tarball)
├── gw-image/                   # OCI Layout directory (included as-is)
│   ├── index.json
│   ├── oci-layout
│   └── blobs/
│       └── sha256/
├── probe/
│   └── kanata-probe            # static ARM64 Linux binary
└── VERSION                     # version string (e.g., v0.1.0)
```

**Naming conventions**:

- Version format: `v<MAJOR>.<MINOR>.<PATCH>` (e.g., `v0.1.0`)
- Archive name always: `kanata-<version>-arm64-macos.tar.gz`
- GitHub Release asset name and tarball top-level directory name both use `kanata-<version>`

### 2. Kernel Strategy

**Standard kernel (vmlinux, kata 3.17.0)**: **bundled in the tarball**.

Rationale: Although a Homebrew formula's `resource` block performs fetch + sha256 verification, downloading the ~170 MB tar.xz on every `brew install` degrades the user experience. Including the vmlinux (~50 MB extracted) in the tarball is more considerate of offline installs and slow connections. Since the kata 3.17.0 kernel is a fixed version, managing the sha256 on the GitHub Release asset side provides equivalent pinning to a formula resource.

**NAT kernel (linux-6.18.5 + LOCALVERSION=-kanata-nat)**: **bundled in the tarball**.

Rationale: A Docker build from source is required, and building on the user's machine is impractical. The artifact produced by the CI `build-nat-kernel` target is included in the GitHub Release asset.

**GitHub Release asset structure**:

```
kanata-v0.1.0-arm64-macos.tar.gz   # all-inclusive tarball
kanata-v0.1.0-arm64-macos.tar.gz.sha256  # SHA-256 checksum
```

The single GitHub Release asset size limit is 2 GB. The total tarball size (binary ~60 MB + 2 kernels ~80 MB + gw image ~20 MB = ~160 MB) fits within the limit.

### 3. Signing Strategy

**CI performs ad-hoc codesign → signature is invalidated via tar.gz transfer → re-sign during formula install**.

Rationale: macOS ad-hoc signing (`codesign --sign -`) embeds signature data (code signature LC) in the binary. The signature bits survive tarball transfer and extraction, but re-signing is effectively required when Gatekeeper or quarantine attributes are involved. Additionally, ad-hoc signatures lack a team ID / certificate, so `xattr -dr com.apple.quarantine` is required for Gatekeeper approval on another machine. The established approach for Homebrew formulas distributing binaries that require entitlements is to call `system "codesign", ...` in the formula's `def install` block.

Conclusion:
1. CI runs `swift build -c release` → `codesign --force --sign - --entitlements signing/vm.entitlements` on all VM binaries, then creates the tarball.
2. At the end of the formula's `install` block, re-sign `bin/kanata`, `bin/kanata-pod-shim`, and `bin/kanata-netd`.

```ruby
# End of formula install block (reference for the implementer — formula implementation is done by the Brew member)
["kanata", "kanata-pod-shim", "kanata-netd"].each do |b|
  system "codesign", "--force", "--sign", "-",
         "--entitlements", "#{HOMEBREW_PREFIX}/share/kanata/vm.entitlements",
         bin/b
end
```

The entitlements file (`signing/vm.entitlements`) is bundled as `share/kanata/vm.entitlements` in the tarball, and the formula places it at the install destination.

### 4. Formula Location

**A separate tap repository `mazrean/homebrew-tap`**.

Rationale:
- kanata is specialized software exclusive to macOS 26 + Apple Silicon, not a general-purpose tool suitable for homebrew-core review, making homebrew-core inclusion inappropriate.
- The tap approach requires only two commands — `brew tap mazrean/tap && brew install mazrean/tap/kanata` — with no significant difference in user experience.
- The tap repository contains a single `Formula/kanata.rb` file.

**Tap auto-update flow**:

1. The kubeapplet repository's CI (`release.yml`) triggers on tag push, uploading the tarball and sha256 to the GitHub Release.
2. The final step of `release.yml` creates a pull request against the `mazrean/homebrew-tap` repository via `gh` CLI or REST API, updating `url` / `sha256` / `version` in `Formula/kanata.rb` to the new version.
3. The tap repository maintainer (mazrean) merges the PR → users obtain the new version via `brew upgrade`.

### 5. Version Numbering

**The git tag `v*` is the single source of truth, embedded into Swift code at build time**.

Embedding pipeline:

```
git tag v0.1.0
  |
CI: git describe --tags --match 'v*' --abbrev=0
  -> version string (e.g., "v0.1.0")
  |
swift build -Xswiftc -DKANATA_VERSION=\"v0.1.0\"
  or
Generate Sources/KanataVersion.swift with: let kanataVersion = "v0.1.0"
  |
kanata --version -> "kanata v0.1.0"
```

The implementation method is up to the QA member. The recommended approach is to have CI auto-generate a `VERSION` file and read it during `swift build` (minimal build-system coupling).

Tag format: `v<MAJOR>.<MINOR>.<PATCH>` (e.g., `v0.1.0`). Pre-releases follow semver: `v0.1.0-alpha.1`, etc.

### 6. Caveats

Content that must appear in the formula's `caveats`:

```
kanata is exclusive to macOS 26 / Apple Silicon. It will not work on other platforms.

Register kanata-netd with launchd before starting:
  sudo launchctl bootstrap gui/$(id -u) \
    $(brew --prefix)/share/kanata/io.kanata.netd.plist

Register and start kanata with launchd:
  launchctl bootstrap gui/$(id -u) \
    $(brew --prefix)/share/kanata/io.kanata.kanata.plist

Uses the vmnet framework (virtual networking).
macOS may prompt for system permission approval on first launch.

Checking logs:
  tail -f /tmp/kanata.log
  tail -f /tmp/kanata-netd.log
```

> **[M19 Correction]** M19 implemented automatic launchd registration via `post_install`. kanata-netd and kanata are auto-registered and started upon `brew install` completion. Users do not need to run `launchctl bootstrap` manually.
>
> Also, the `sudo launchctl` in the caveats above is incorrect. `kanata-netd` holds the `com.apple.security.virtualization` entitlement and operates as a gui domain user agent, so `sudo` is not needed. The correct command is:
>
> ```bash
> launchctl bootstrap gui/$(id -u) \
>   $(brew --prefix)/share/kanata/io.kanata.netd.plist
> ```
>
> From M19 onward, `post_install` runs the above automatically, so the caveats should describe log-checking, status-checking, and pre-uninstall bootout procedures instead of manual steps. See `docs/user/installation.md` and the M19 design document (`docs/design/m19-brew-autostart.md`) for the actual text.

The launchd plists are generated in the formula's `install` block and placed in `$(brew --prefix)/share/kanata/`. The python3 generation logic from the `kanata-install` / `netd-install` Make targets is ported to formula Ruby code.

---

## Instructions for Implementers

### CI Member (release.yml)

**Responsibility**: Implement a tag-driven release in the GitHub Actions workflow.

Required steps:
1. Trigger on `on: push: tags: ['v*']`
2. Retrieve version via `git describe --tags --match 'v*' --abbrev=0` → store in env var `KANATA_VERSION`
3. `swift build -c release` → `make sign` (run `codesign --force --sign - --entitlements signing/vm.entitlements` against VM_BINARIES)
4. `make build-nat-kernel` (requires Docker)
5. `make build-gw-image` (requires Docker)
6. `make build-kanata-probe`
7. Invoke the tarball creation script (`scripts/bundle.sh`) to produce `kanata-${KANATA_VERSION}-arm64-macos.tar.gz`
8. `shasum -a 256 kanata-${KANATA_VERSION}-arm64-macos.tar.gz > kanata-${KANATA_VERSION}-arm64-macos.tar.gz.sha256`
9. `gh release create ${KANATA_VERSION} --title "kanata ${KANATA_VERSION}" kanata-${KANATA_VERSION}-arm64-macos.tar.gz kanata-${KANATA_VERSION}-arm64-macos.tar.gz.sha256`
10. Read the sha256 value and update `Formula/kanata.rb` in `mazrean/homebrew-tap` via a PR

Runner requirements: macOS 26 + Apple Silicon (self-hosted) + Docker Desktop

**Output file paths**:
- tarball: `kanata-${KANATA_VERSION}-arm64-macos.tar.gz`
- sha256: `kanata-${KANATA_VERSION}-arm64-macos.tar.gz.sha256`

### Pkg Member (bundle script + Makefile release target)

**Responsibility**: Implement the tarball assembly script `scripts/bundle.sh` and the Makefile `release` target.

`scripts/bundle.sh` specification:
- Arguments: `$1` = version string (e.g., `v0.1.0`), `$2` = release build directory (e.g., `.build/arm64-apple-macosx/release`)
- Preconditions: the following must already exist:
  - `$2/kanata`, `$2/kanata-pod-shim`, `$2/kanata-netd` (signed)
  - `.artifacts/kernel/vmlinux`
  - `.artifacts/nat-kernel/vmlinux`
  - `.artifacts/gw-image/` (OCI layout)
  - `.build/kanata-probe/kanata-probe`
  - `signing/vm.entitlements`
- Output: `kanata-${VERSION}-arm64-macos.tar.gz`
- Directory structure follows the layout in this ADR §Decision-1

Makefile `release` target:

```makefile
release: build build-kanata-probe build-nat-kernel build-gw-image fetch-kernel
    @$(MAKE) sign RELEASE=1  # or sign the release build
    @bash scripts/bundle.sh $(KANATA_VERSION) $(RELEASE_DIR)
```

The `KANATA_VERSION` variable is passed from CI. For local runs: `make release KANATA_VERSION=v0.1.0`.

### Brew Member (Formula + tap update workflow)

**Responsibility**: Implement `Formula/kanata.rb` in the `mazrean/homebrew-tap` repository and set up the tap update workflow.

Formula file path: `Formula/kanata.rb`

What the formula must do:
1. Set `url` to `https://github.com/mazrean/kubeapplet/releases/download/<version>/kanata-<version>-arm64-macos.tar.gz`
2. Set `sha256` (auto-updated by CI)
3. Install the 3 binaries under `bin/`
4. Install `share/kanata/vm.entitlements`
5. Generate launchd plists and place them in `share/kanata/` (port the python3 generation logic from `kanata-install` / `netd-install` to Ruby)
   - Include in ProgramArguments: `--kernel-path`, `--nat-kernel-path`, `--shim-binary`, `--artifacts-dir`, `--run-dir`, `--pod-subnet 192.168.210.0`, `--netd-service io.kanata.netd`, `--kubelet-port 10250`
   - Standard kernel path: `opt_share/"kanata/kernel/vmlinux"`
   - NAT kernel path: `opt_share/"kanata/nat-kernel/vmlinux"`
   - shim binary path: `opt_bin/"kanata-pod-shim"`
   - artifacts-dir: `var/"kanata/artifacts"` (or `~/.kanata/artifacts`)
   - run-dir: `var/"kanata/run"` (or `~/.kanata/run`)
6. kanata-netd plist: `--subnet 192.168.210.0 --mask 255.255.255.0` with MachServices `io.kanata.netd`
7. Re-sign all 3 binaries: `system "codesign", "--force", "--sign", "-", "--entitlements", (share/"kanata/vm.entitlements").to_s, b`
8. Place `kernel/`, `nat-kernel/`, `gw-image/`, `probe/` under `share/kanata/`
9. Include the content from §Decision-6 in caveats

Tap update workflow: place `.github/workflows/update-formula.yml` in the `mazrean/homebrew-tap` repository, triggered from kubeapplet's `release.yml` via `repository_dispatch` or `workflow_dispatch`.

### QA Member (version embedding + README + integration)

**Responsibility**: Embed the version string in `kanata --version`, update the README, and perform integration testing.

Recommended version embedding implementation:
- Add a Makefile target `generate-version` that generates `Sources/kanata/Version.swift` (or similar path):

```makefile
generate-version:
    @echo 'let kanataVersion = "$(KANATA_VERSION)"' > Sources/kanata/Version.swift
```

- Call `generate-version` before `swift build`
- Pass `kanataVersion` to the `kanata --version` subcommand or `ArgumentParser`'s `.version`

Content to add to README:
- Installation instructions: `brew tap mazrean/tap && brew install mazrean/tap/kanata`
- Prerequisites: macOS 26 / Apple Silicon only
- launchd startup procedure
- Log checking instructions (`/tmp/kanata.log`, `/tmp/kanata-netd.log`)

---

## Consequences

- GitHub Releases is the single source of distribution management; the formula only needs to pin the sha256 to guarantee integrity.
- Bundling in the tarball means `brew install` completes even in offline environments or on slow connections.
- Ad-hoc re-signing happens during formula install, requiring no additional user action.
- The NAT kernel build requires Docker, so CI runners must be self-hosted macOS 26 ARM64 machines with Docker available.
- kanata will not be submitted to homebrew-core since it does not go through Homebrew formula review.
