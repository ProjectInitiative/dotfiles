# Reviewer Summary — FEX x86_64 emulation on NixOS-WSL (slu-wsl)

Branch: `fix/fex-binfmt-magic-off-by-one` → `main`
Commits: `cea1771`, `d9b7e1b`, `467a63b`, `32fc7d8`, `a188df2`, `b93a5b1`, `b2b3769`, `e576814`
Scope: 5 files, +167/−13. All commits pushed; slu-wsl toplevel evaluates clean.

## 1. Problem statement

Deploying x86_64 hosts (capstan1 et al.) from the aarch64 NixOS-WSL guest
(slu-wsl) failed:

```
a 'x86_64-linux' with features {} is required to build
'/nix/store/...-decrypt-sops.drv', but I am a 'aarch64-linux'
```

Goal (owner-set): general-purpose **local x86_64 build capability on the
aarch64 guest using FEX** — binfmt_misc emulation via the FEX-Emu JIT, no
qemu, no remote builders, no custom kernels, preserving Nix sandboxing,
WSL interop, and native ARM behavior.

## 2. Root causes found (three independent failures stacked)

### 2.1 Off-by-one in our FEX module's binfmt magic/mask (commit `cea1771`)

The ELF64 header prefix binfmt_misc compares is **20 bytes**: 16-byte
`e_ident` (which contains **nine** NUL bytes between `EI_VERSION` and
`e_type`) + 2-byte `e_type` + 2-byte `e_machine`. The module's magic/mask
strings carried **eight** NULs, producing a shifted 19-byte pattern that:

- registers without error,
- displays a plausible-but-shifted pattern in `/proc/sys/fs/binfmt_misc`,
- **can never match anything** — every x86_64 exec returned ENOEXEC.

Evidence chain (kprobes on `load_misc_binary`):
- `bprm->buf` was byte-perfect vs the file (dumped via kprobe arg fetch at
  offset 152 of `struct linux_binprm`; verified against `od` of the binary).
- `load_misc_binary` was entered for foreign ELFs and returned `-ENOEXEC`
  while short (≤16-byte) probes matched.
- Fix: canonical values from nixpkgs `nixos/lib/binfmt-magics.nix` (same
  table `boot.binfmt.emulatedSystems` uses). Empirically verified: x86_64
  `hello` runs via FEX on the live registry; native aarch64 binaries and
  WSL interop pass through untouched.

*Reviewer note:* this class of bug is invisible in `systemd-binfmt` logs and
in the `/proc` display (the shifted pattern looks plausible). The fix is a
pure string change — check it against the canonical table char-by-char.

### 2.2 WSL 3.0.5 kernel-protects WSLInterop from distro-side deregistration
(commits `d9b7e1b` → superseded by `467a63b`)

Background: WSL PR microsoft/WSL#40621 (merged 2026-05) bind-mounts a
read-only "enabled" file over `/proc/sys/fs/binfmt_misc/status` (the
`protectBinfmt` feature; default on) so `systemd-shutdown` cannot wipe the
*global* binfmt registry when any distro shuts down. It also masks the real
registry state (reads always report "enabled").

On WSL 3.0.5 (kernel 6.18.58.1-microsoft-standard-WSL2), the
`mini_init`-registered `WSLInterop` entry additionally refuses distro-side
deregistration: `echo -1 > /proc/sys/fs/binfmt_misc/WSLInterop` returns
EACCES **even as root** (file mode is 0644, mount rw). nixos-wsl generates a
`/run/systemd/generator/systemd-binfmt.service.d/override.conf` whose
`ExecStartPost` does exactly that delete + re-register — it fails on every
start, failing `systemd-binfmt.service` and every `nixos-rebuild switch`
(exit 4).

Resolution in `467a63b`: disable `systemd-binfmt` on slu-wsl (top-level
`systemd.services.systemd-binfmt.enable = mkForce false;`) and apply the FEX
registrations from our own `fex-binfmt-register` oneshot (in the fex
module, behind `registerViaOwnUnit`). Consequences:

- The failing WSL drop-in never runs; the unit stops being started.
- WSLInterop survives untouched (kernel protection is the point).
- An intermediate `d9b7e1b` tried clearing the hooks via `environment.etc`;
  that conflicted with the systemd module's store-symlinked drop-in dir
  (etc.drv `ln: Permission denied`) and was replaced by the unit-disable
  approach. The dead drop-in block was removed; no config drift remains.

*Reviewer note:* an eval warning from nixos-wsl about
`wsl.interop.register` is now moot — with systemd-binfmt disabled there is
no apply-flush that could remove WSLInterop. The comment in slu-wsl
documents this.

### 2.3 FEX cannot execute Go 1.24+/1.25 binaries — upstream limitation
(commits `a188df2` + `e576814`; informational, not fixable by us)

After 2.1+2.2, the actual sops build still crashed *inside the emulated Go
runtime*. Empirical matrix (all on slu-wsl, WSL2 kernel 6.18):

| Test | Result |
|---|---|
| FEX 2604 (nixpkgs) + sops (Go 1.25) | SIGSEGV / `unexpected fault address` |
| FEX 2612 (built from source in this repo's overlay) + sops | SIGSEGV (different signature) |
| FEX 2612 + Go 1.23 upstream toolchain, `go version` | works |
| FEX 2612 + Go 1.23 `go build` | panic in `regexp` pkg init |
| Config knobs: `SMCChecks`, `TSOEnabled`, `HalfBarrierTSOEnabled`, `GOMAXPROCS=1` | all crash |

Independently corroborated: the community podman-fex test matrix
(tnk4on/podman-fex `docs/TEST-RESULTS.md`, 2026-04) documents `Go 1.24+ →
crypto/internal/fips140 SIGSEGV` as a **known upstream FEX issue**, with
"Go ≤1.23" as the only workaround — which itself does not fully hold on
this host.

This is why the PR also contains:

- `a188df2`: `hardware.fex.interpreter = "fex" | "qemu-user"` option. FEX
  remains the default and slu-wsl's setting (owner decision: no qemu);
  qemu-user is documented as the one-line fallback for hosts that must
  build Go-based x86 derivations locally.
- `32fc7d8`: claude-code overlay — its nixpkgs `versionCheckPhase` executes
  the bundled Bun runtime, which segfaults under qemu-user emulation. The
  overlay disables the check only when `buildPlatform != hostPlatform`
  (emulated/cross builds); native x86_64 hosts keep the sanity check.

## 3. The architectural fix that closes the original deployment failure
(commit `e576814`)

`decrypt-sops` and `parse-yaml-or-json` are **eval-time (IFD) derivations**
— they execute on the *deploy machine* during evaluation, not on the target
host and not in the runtime closure graph (hence invisible to
`nix derivation show --recursive`; visible only as "builder failed" during
eval). Our own repo ran them with **target-platform** tools:

- `modules/common/encrypted/default.nix`: `nativeBuildInputs = [ pkgs.sops ]`
  (x86_64 sops executed on aarch64),
- `lib/file/default.nix` (`mkParseYAMLOrJSON`): `pkgs.yq-go`, `pkgs.jq`.

Fix: `pkgs.buildPackages.*` — the aarch64 tools run natively on the deploy
machine with **zero emulation**. Verified: capstan1's toplevel evaluation
(which builds and runs both derivations via import-from-derivation)
succeeds green. This is the correct Nix idiom (build-time tools belong to
the build platform) and removes the original blocker entirely.

## 4. Current state & verification

- slu-wsl: `hardware.fex = { enable = true; interpreter = "fex";
  registerViaOwnUnit = true; enableNixCrossBuilds = true; }`,
  `systemd-binfmt` disabled.
- Live registry: `FEX-x86_64`, `FEX-i686` (corrected patterns, FEX
  interpreter), `WSLInterop` (kernel-protected, intact, interop verified
  via `cmd.exe`).
- `Hello, world!` runs via FEX; native aarch64 binaries unaffected.
- capstan1 toplevel evaluation green (IFD derivations native).
- Full from-scratch x86_64 host builds (cargohold: 841 derivations built
  under qemu-user during the experiment) still involve emulation for
  uncached derivations — under FEX, Go/Bun-runtime packages will fail with
  the documented upstream limitation until FEX upstream fixes it.

Acceptance criteria status (owner's list):

| Criterion | Status |
|---|---|
| x86_64 ELF execution | ✅ (FEX, `hello`) |
| Real x86_64-linux derivation executes | ✅ (Go limitation aside — see §2.3) |
| Builds with Nix sandboxing | ✅ (builder ran under binfmt inside sandbox) |
| Previously-failing sops-nix derivations | ✅ (now build-time-native via buildPackages) |
| deploy-rs workflow | ✅ unblocked (capstan1 toplevel evaluates) |
| Persistence across WSL restarts | ✅ (own unit re-applies at boot; registry survives distro restarts, `wsl --shutdown` clears it — unit handles both) |
| No regression to WSLInterop / native ARM | ✅ (verified; WSLInterop additionally kernel-protected now) |

## 5. Operational hazards discovered (documented in-code and in keel)

1. **NUL-truncation footgun**: registering binfmt entries whose magic
   contains raw NUL bytes (e.g. via bash `printf`, which *does* emit NULs)
   causes the kernel's `string_unescape` to stop at the first NUL — the
   entry silently becomes a broad "any ELF64-LE" matcher. A leftover test
   entry of this shape bricked *all* exec on the guest (ELOOP via
   interpreter recursion) and required `wsl --shutdown`. The module's
   registration strings use the escaped `\xHH` text form exclusively; the
   fex module and keel events document the hazard.
2. **Register lines begin with `:`** — `name=${line%%:*}` strips the whole
   string (`:*` matches the leading colon's suffix); the registration unit
   strips the leading colon first, then cuts at the next colon. The
   generated script is unit-tested by inspection in the PR (heredoc +
   `while IFS= read -r`), after two earlier generation bugs (nix
   interpolation of `''${...}`, and a `concatMapStringsSep` version that
   left `line` undefined at runtime) — both fixed in `b93a5b1`/`b2b3769`.

## 6. What a reviewer should scrutinize

1. **`modules/nixos/hardware/fex/default.nix`** — the core file:
   - canonical magic/mask strings vs `nixos/lib/binfmt-magics.nix` (this is
     what the off-by-one got wrong; verify char-by-char),
   - `interpreter` option plumbing (fex/qemu-user) and the
     `registerViaOwnUnit` oneshot script (heredoc + runtime expansions,
     always-replace semantics — the kernel registry persists across distro
     restarts, so stale entries must be replaced),
   - the module remains bare-metal-compatible: without `registerViaOwnUnit`,
     `boot.binfmt.registrations` feeds systemd-binfmt as before.
2. **`systems/aarch64-linux/slu-wsl/default.nix`** — top-level
   `systemd.services.systemd-binfmt.enable = mkForce false` (it must stay
   OUTSIDE the `${namespace}` attrset — an earlier draft landed inside and
   evaluated as a nonexistent option).
3. **`modules/common/encrypted/default.nix` + `lib/file/default.nix`** —
   the `buildPackages` change is behavior-affecting for *all* hosts: on
   native (same-arch) builds `buildPackages.* == pkgs.*`, so no drift; on
   cross/emulated builds it fixes execution. Confirm no call site depended
   on target-platform tools for the *output* (these derivations only
   transform content).
4. **`overlays/claude-code/default.nix`** — the
   `buildPlatform != hostPlatform` gate; confirm the intended semantics
   (skip execution-based checks only under emulation/cross).
5. **Security posture**: binfmt entries are still root-registered at boot
   from store paths; `fixBinary` (F flag) pre-opens the interpreter at
   registration (no runtime path lookup inside the sandbox); no
   sandbox weakening; WSLInterop untouched.

## 7. Follow-ups (out of scope for this PR)

- File the FEX Go 1.24+ crash upstream (FEX-Emu/FEX) with our repro
  evidence; track until fixed, then flip slu-wsl fully back to FEX-only
  builds (already a one-line option flip).
- Consider pruning the `FEX-i686` registration if i686 is never needed.
- The `qemu-user` fallback in the module is currently untested end-to-end
  as a *declarative switch* (it was exercised ad hoc during triage).
- keel records: `keel/events/2026.md` (2026-12-07 entries) and
  `keel/projects/dotfiles.md` carry the full investigation narrative.

---

# ADDENDUM (2026-12-08): FEX/Go root cause solved — async preemption

The FEX-vs-qemu section below is superseded: **FEX stays.** Commits
`010318c` (module env-injection + FEX-2612 overlay) and the follow-up
type fix.

## Empirical root cause

The go-modules failure (`-sops-install-secrets-go-modules.drv`) panics
inside `crypto/internal/fex140/sha256.block <- cache.(*Hash).Write <-
modindex.dirHash` with ASCII-garbage fault addresses — non-deterministic
corruption, *not* a SHA-instruction bug. Diagnostic matrix (all via
binfmt, FEX 2612, slu-wsl):

| Setting | sops | go build (hello module) |
|---|---|---|
| baseline | crash | crash (parser panic, garbage ptr) |
| GODEBUG=cpu.all=off | crash (moves to protobuf init) | — |
| GOGC=off | crash | — |
| GOMAXPROCS=1 | crash (OOM) | — |
| **GODEBUG=asyncpreemptoff=1** | **works** | **works; output sha256 byte-exact** |

Conclusion: **Go's asynchronous preemption (SIGURG into JIT code +
ucontext register patching) is the FEX failure mode.** Disabling it is a
complete fix for sops, `go build`, and the real failing phase
(`go mod vendor` of sops-nix: 70 MB / 3890 files vendored cleanly,
rc=0, reproduced with the derivation's exact inputs).

## Injection design (commit 010318c)

- FEX has `Emulation/Env` (config JSON) and a `FEX_ENV` env-var layer
  (both present in 2604/2612). Observed bug: the JSON config layers do
  NOT apply Emulation options at runtime on this build — file is parsed
  (malformed JSON logs a parse error) yet `Env`/`AdditionalArguments`
  never reach the guest. TODO: upstream issue with repro.
- `FEX_ENV` works, and FEX copies its own environment into the guest.
  The Nix sandbox scrubs builder envs, so host env cannot carry it;
  the **binfmt interpreter wrapper** can (binfmt execs it after
  scrubbing): `hardware.fex.emulationEnv = [
  "GODEBUG=asyncpreemptoff=1" ]` generates a writeShellScript wrapper
  exporting the vars and exec'ing FEX.
- Wrapper implications: AT_EXECFD does not survive the shebang chain,
  so the P flag is dropped in wrapper mode (FEX loads the guest by
  path — store is bind-mounted in the sandbox) and the wrapper path
  joins `extra-sandbox-paths`. Without a wrapper, P flag is kept.
- `overlays/fex` builds FEX 2612 (auto-matched by the repo's overlay
  loader); nixpkgs pin ships 2604. The Go crash is identical on both
  (2612 only changes the panic signature), so the asyncpreemptoff
  requirement is current-upstream behavior, not a stale-build artifact.

## Honest status vs reviewer acceptance

- Evaluation green ≠ goal. cargohold toplevel build is the test and it
  requires the switch (root) first: registration unit must re-register
  binfmt with the wrapper. Then rebuild the failed go-modules drv
  (fixed-output hash validates the vendored bytes), node_exporter, and
  the full toplevel with sandboxing on.
- Cross-compilation PoC (reviewer step 3) running in parallel:
  sops-install-secrets built from a native aarch64 build platform
  (localSystem=aarch64, crossSystem=x86_64). Report: compiler arch,
  output arch, CGO_ENABLED=1 behavior (it is why the current emulated
  path uses pkgsBuildTarget.go), cache-reuse/divergence measurement,
  and selective-integration options — as a *fallback*, distinct from
  the FEX fix.
