# M19 Design: Self-Contained brew install Architecture

- Created: 2026-06-18
- Author: architect
- Target milestone: M19
- Status: Confirmed

---

## 1. Goal

```
brew tap mazrean/tap
brew install mazrean/tap/kanata
```

These 2 commands alone complete launchd registration and startup. Users do not need to run `launchctl` manually.

---

## 2. Prerequisite Clarifications and Documented Bug Reports

### 2.1 Why sudo is not required

`kanata-netd` can operate the vmnet framework because it holds the `com.apple.security.virtualization` entitlement — root privileges are not required.

- This entitlement is declared in `signing/vm.entitlements`.
- `Makefile` targets `kanata-install` / `netd-install` both use `launchctl bootstrap gui/$(id -u)` — no `sudo` anywhere.
- netd also runs as a gui domain user agent. Because the Mach service connection is made as `io.kanata.netd` in the gui domain, it must be placed in the same domain as kanata.

### 2.2 Documentation Bugs

The "requires `sudo`" statements in the files below are **incorrect** — they are not architectural constraints. The documentation owner (Task #4) should fix them.

| File | Incorrect Location |
|---|---|
| `docs/adr/0015-homebrew-release-distribution.md` §6 | `sudo launchctl bootstrap gui/$(id -u)` |
| `docs/user/installation.md` | Same |

Correct form:

```bash
launchctl bootstrap gui/$(id -u) \
  $(brew --prefix)/share/kanata/io.kanata.netd.plist
```

---

## 3. Auto-Registration in post_install: Execution Order and Ruby Code Snippet

### 3.1 Execution Order

```
install block (runs outside sandbox)
  1. Place binary in bin/
  2. Place kernel, plist, entitlements in share/kanata/
  3. Re-sign 3 binaries with vm.entitlements via codesign ← must complete first

post_install block (sandbox handling: see §6)
  4. mkpath var/kanata/artifacts, var/kanata/run
  5. launchctl bootout gui/<uid> io.kanata.netd.plist  (suppress with || true)
  6. launchctl bootstrap gui/<uid> io.kanata.netd.plist
  7. launchctl bootout gui/<uid> io.kanata.kanata.plist (suppress with || true)
  8. launchctl bootstrap gui/<uid> io.kanata.kanata.plist
```

Reason netd is registered first: kanata startup requires the `io.kanata.netd` Mach service.

### 3.2 Ruby Code Snippet

The implementer (Task #2) incorporates this snippet into `post_install` in `Formula/kanata.rb`.

```ruby
def post_install
  # Create working directories
  (var/"kanata/artifacts").mkpath
  (var/"kanata/run").mkpath

  uid = `id -u`.strip

  # Register netd (idempotent: bootout first to avoid conflicts)
  netd_plist = (share/"kanata/io.kanata.netd.plist").to_s
  quiet_system "launchctl", "bootout", "gui/#{uid}", netd_plist  # suppress failure if not registered
  system "launchctl", "bootstrap", "gui/#{uid}", netd_plist

  # Register kanata (same)
  kanata_plist = (share/"kanata/io.kanata.kanata.plist").to_s
  quiet_system "launchctl", "bootout", "gui/#{uid}", kanata_plist  # suppress failure if not registered
  system "launchctl", "bootstrap", "gui/#{uid}", kanata_plist
end
```

`quiet_system` suppresses stderr and does not abort on non-zero exit. This matches the intent of silently ignoring `bootout` failures (service not yet registered). `system` is kept for the `bootstrap` side to surface failures explicitly. However, per the sandbox risk in §6, calls may fail with `Operation not permitted`. In that case, fall back to §7.

---

## 4. Idempotency

Homebrew runs `post_install` on every `brew upgrade`. To avoid conflicts on re-registration,
each service is registered in the order **bootout → bootstrap**.

- Failure of `bootout` (service not yet registered) is ignored.
- `bootstrap` returns `Operation not permitted` if the `Label` in the plist is already registered.
  The bootout before it prevents this.

This design mirrors the `Makefile` `kanata-install` / `netd-install` pattern:

```makefile
@launchctl bootout gui/$$(id -u) $(KANATA_PLIST) 2>/dev/null || true
@launchctl bootstrap gui/$$(id -u) $(KANATA_PLIST)
```

---

## 5. Residual Issues After Uninstall and Handling Strategy

### 5.1 Problem

`brew uninstall` removes binaries and `share/kanata/`, but the LaunchAgent registration remains.
With `KeepAlive: true`, launchd keeps trying to start the binary after it's gone and repeatedly errors.

### 5.2 Homebrew API Limitation

The stable Homebrew formula API has **no uninstall hook**. `def uninstall` is not defined in the DSL.
Cask has an `uninstall` directive, but Formula does not.

### 5.3 Adopted Strategy: caveats notice only

**The `service` block is not adopted.** Rationale is detailed in §6.2.

The only way to stop the service before uninstalling is via manual `launchctl bootout` instructions in caveats.

#### Inform users of manual bootout procedure via caveats

```
Before uninstalling, deregister the launchd services:
  launchctl bootout gui/$(id -u) \
    $(brew --prefix)/share/kanata/io.kanata.kanata.plist
  launchctl bootout gui/$(id -u) \
    $(brew --prefix)/share/kanata/io.kanata.netd.plist

Then:
  brew uninstall mazrean/tap/kanata
```

#### Consistency with Makefile

`Makefile` targets `kanata-uninstall` / `netd-uninstall` are for developers and follow a separate
path from Homebrew users. Both operate independently.

**Why `brew services stop` cannot stop the service**: The launchd label generated by the `service do` DSL
is `homebrew.mxcl.kanata`, which is a **different job** from the `io.kanata.kanata` job registered by `post_install`.
`brew services stop` only operates on `homebrew.mxcl.kanata` and does not reach `io.kanata.kanata`.

---

## 6. Relationship with Homebrew `service do` DSL / `brew services`

### 6.1 Why launchctl is called directly in `post_install`

`brew services start kanata` is a separate command from `brew install`.
The M19 requirement — "complete with `brew install` alone" — can only be met
by registering directly in `post_install`.

Defining only a `service` block and asking users to run `brew services start` does not satisfy the requirement.

### 6.2 The `service` block is **not adopted**

The launchd label generated by the `service do` DSL is `homebrew.mxcl.kanata`,
which is a **completely different job** from the `io.kanata.kanata` job registered by `post_install`.
This causes the following problems:

- Running `brew services start kanata` **starts a duplicate process** as `homebrew.mxcl.kanata`.
  Both jobs have `KeepAlive: true`, causing vmnet / VM resource conflicts that break behavior.
- `brew services stop kanata` only stops `homebrew.mxcl.kanata` and does not stop `io.kanata.kanata`.
  It cannot serve as a shutdown path before uninstalling.

For these reasons, the `service` block is not included in the Formula.
The design operates entirely independently of `brew services`.

---

## 7. post_install and sandbox: Risk Assessment and Fallback

### 7.1 Risk

The Homebrew `install` phase runs under `sandbox-exec`. Whether `post_install` runs under the same
sandbox profile is not explicitly documented.

Known facts:
- Calling `launchctl bootstrap gui/...` inside a `test` block results in `Operation not permitted` (Issue #5393).
- Homebrew's sandbox profile may not allow the service bootstrap subcommand of `launchctl`.
- A constant `SUPPORTED_NETWORK_ACCESS_PHASES = [:build, :test, :postinstall]` exists and distinguishes
  postinstall, but this is a separate control from sandbox enable/disable.

### 7.2 What QA must verify on a real machine

**QA must verify on a real machine**:

```bash
brew reinstall mazrean/tap/kanata
# → Confirm whether launchctl in post_install succeeds
# → Success: auto-registration works
# → Failure (Operation not permitted): adopt fallback in §7.3
```

### 7.3 Fallback: Switch to caveats notice

If launchctl in `post_install` is blocked by the sandbox, remove the launchctl calls from
`post_install` and only show instructions in caveats. In this case, the user experience
does not change from the current "manual registration" flow.

```ruby
def caveats
  <<~EOS
    To register and start with launchd:
      launchctl bootstrap gui/$(id -u) \\
        #{opt_share}/kanata/io.kanata.netd.plist
      launchctl bootstrap gui/$(id -u) \\
        #{opt_share}/kanata/io.kanata.kanata.plist
  EOS
end
```

---

## 8. Instructions for Implementers

| Task | Owner | Reference |
|---|---|---|
| Implement §3.2 `post_install` in `Formula/kanata.rb`. Add `service` block per §6.2. | Task #2 | §3, §6 |
| Verify consistency with `Makefile` `kanata-uninstall` / `netd-uninstall` | Task #3 | §5 |
| Fix sudo misdocumentation in `docs/adr/0015` §6 and `docs/user/installation.md` | Task #4 | §2.2 |
| Verify on a real machine that launchctl succeeds in `brew reinstall` post_install. Check for double-registration conflict with `brew services`. | Task #5 | §6.2, §7.2 |

---

## 9. Summary of Design Decisions

1. **Direct launchctl in post_install**: The only way to complete with `brew install` alone.
2. **bootout → bootstrap order**: Guarantees idempotency. Same pattern as Makefile.
3. **Register netd first**: kanata depends on the Mach service.
4. **sudo not required**: Entitlement signing makes root unnecessary. Existing documentation's sudo references are bugs.
5. **service block not adopted**: The `service do` DSL label `homebrew.mxcl.kanata` is a different job from `io.kanata.kanata`, creating a double footgun — double process on `brew services start` and inability to stop on `brew services stop`. Stopping before uninstall is handled only via `launchctl bootout` in caveats.
6. **sandbox uncertain**: Risk that launchctl in post_install may be blocked. Verify on a real machine with QA; select fallback based on outcome.
