# Surface Laptop Ultra (N1X) — loft / tailscaled idle CPU + FEX x86_64 emulation HANDOFF

**Date**: 2026-12-21
**Status**: loft + tailscaled + 20 W idle **root-caused and fixed (pending push/rebuild)**.
FEX x86_64 emulation **fixed and committed on a branch** — capstan1 host build
now gets past `sops`, `pi-coding-agent` and `ghidra`, blocked at
`linux-config-7.3.10` (`.config: Is a directory`, unresolved).

This doc is the full handoff. Read it top to bottom before touching anything.

---

## 0. TL;DR

| area | finding | state |
|---|---|---|
| `loft` 33% CPU | remote cache check listed the **entire 197k-object bucket** per store-path batch (~60 MiB, ~40 s each) | patched — branch `fix/bulk-list-loop` |
| `tailscaled` 28% | not DNS. Endpoint re-discovery loop + loft's tunnel traffic; idle floor 1.93% | explained; optional sysctl |
| 20 W battery idle | kernel built **without `CONFIG_NO_HZ_IDLE`** → 4 ms tick on all 20 CPUs → deep idle states never entered | identified, not fixed |
| FEX (x86_64 on aarch64) | ELF magic off-by-one + Go async preemption + V8 half-barrier TSO + argv[0] loss | fixed — branch `fex-binfmt-fixes` |
| capstan1 x86_64 build | blocked at `linux-config-7.3.10`: `.config: Is a directory` | **unresolved** |

---

## 1. Repo / branch state (2026-12-21 ~23:40)

### `~/dotfiles`
- branch **`fex-binfmt-fixes`** — commits `74eebe9`, `0c23270`; `main` is back at `4a3b5a6` (origin/main).
  - `git diff main..fex-binfmt-fixes -- modules/nixos/hardware/fex/default.nix`
- **uncommitted** in the worktree: `modules/home/suites/ai/default.nix` — the
  `BUILD_X86_ON_ARM` guard (see §5.3). Other modified files (firefox, 3d-printing,
  flake.lock, …) are pre-existing user work, not from this session.
- live binfmt → `/nix/store/byhp964…-fex-binfmt-wrapper/bin/fexwrap` (hand-registered).
  **Module changes are committed but not applied** — `nixos-rebuild switch` will
  move the registrations back under `systemd-binfmt` (and pick up the uncommitted
  ai-module change).

### `/tmp/loft` — **EPHEMERAL, push it or it is lost**
- clone of `github:projectinitiative/loft` at locked rev `1364917`, branch
  **`fix/bulk-list-loop`**:
  - `cc138d0` fix: stop re-listing the entire S3 bucket on every store-path batch
  - `4f8d560` chore: sync Cargo.lock (0.3.2 → 0.3.3) + refresh cargoHash
- `cargo check`, `cargo fmt --check`, `cargo clippy` clean; `nix build .#default`
  succeeds and the binary contains the new code.

### scratch (all `/tmp`, disposable)
`fexprobe.sh`, `fexwrap*.c`, `fexwrap-build.nix`, `pytest*.nix`, `kbtest/`.

---

## 2. loft — the S3 bucket listing loop (FIXED)

**Symptom**: `loft` 33% CPU during a rebuild, `tailscaled` 28%, `napi/phy*` 5%.

**Root cause**: `CacheChecker::check_paths` had a `paths_to_check_remote.len() > 100`
branch that called `list_all_narinfo_keys()` — paging **every object** in the
bucket. The bucket has **197,087 objects**; one listing = **~60 MiB / 34–45 s**
over tailscale0.

Why it fired on every batch: the ~2,700 upstream-signed paths dropped by
`filter_out_sig_keys` were **never recorded** in the local redb cache, so every
batch re-checked them (always >100) and re-listed the bucket.

**Measured** (20:18–20:25, one rebuild): 40 batches, **20 full listings**,
~1.2 GiB. `tailscale0` rx for the session ≈ 2.87 GB.

**Fix** (branch `fix/bulk-list-loop`):
1. `nix_store_watcher.rs` — record signature-skipped paths in the local cache.
2. `cache_checker.rs` — drop the `>100 → list_all_hashes()` branch; always per-key
   HEADs with concurrency `max(upload_threads, 32)`.
3. `s3_uploader.rs` — two per-path `info!` → `debug!`.
4. `nixos/module.nix` — `after`/`wants` += `tailscaled.service` (boot-time
   MagicDNS race: loft was exiting with a DNS error before tailscaled came up).
5. `Cargo.lock` + `devenv.nix cargoHash` — the lock was stale (0.3.2 vs
   Cargo.toml 0.3.3); any `cargo` run rewrote it and broke the vendor hash.
   New hash `sha256-F8VJivVRyE/xzuc20LS7VudYkx4zEfE1VPl1jvgXow4=` (verified).

---

## 3. tailscaled — not DNS

- **Idle floor: 1.93% of one CPU** (116 ticks/60 s, reproduced twice, nothing else running).
  The 15.9% reading was contaminated by `strace`/metrics polling.
- **Not DNS**: `resolvectl monitor` showed only normal browser lookups;
  `tailscaled` logged `no upstream resolvers set, returning SERVFAIL` **3× in 45 min**.
  The "DNS" noise is `systemd-resolved: tailscale0: Bus client set search domain
  list to: ~taildeab2.ts.net, taildeab2.ts.net` — a config **write** every
  **2.07 s** (29/min, **118,007** since Dec 14). Cheap (0.5 D-Bus calls/s).
- **What it actually does**: `netcheck_report` / `update_endpoints` / `restun` /
  `portmap_upnp|pmp|pcp_sent` all **3 per 60 s** (one 20 s re-discovery cycle) +
  `magicsock_disco_sent_ping` **~1.55/s**. Endpoint list flaps between two
  equivalent sets (18 changes in 45 min). 7 of 20 `:41641` UDP flows are
  `UNREPLIED` — to `104.54.217.39:<random>` (hairpin, same NAT) and `10.42.x.x`
  (pod-network IPs from the non-hostNetwork tailscale proxies).
- **capstan2 is healthy**: proxies Running 0 restarts 5–19 d; `tailscale ping`
  shows 3–4 ms direct paths to capstan1/2/3/astrolabe. "4 direct / 47 online" is
  lazy path setup — 41 peers have zero traffic.
- **Optional**: `net.netfilter.nf_conntrack_udp_timeout = 300` on the capstans
  (`~/dotfiles/modules/nixos/hosts/capstan/default.nix:147` has a commented-out
  `boot.kernel.sysctl` block). `ProxyClass` CRD has **no** `hostNetwork` field in
  the installed operator — cannot pin the proxies to host networking without an
  operator upgrade.

---

## 4. 20 W battery idle — `CONFIG_NO_HZ_IDLE` is not set

```
CONFIG_NO_HZ_COMMON=y
# CONFIG_NO_HZ_IDLE is not set
CONFIG_NO_HZ_FULL=y          # but nohz_full= is empty
CONFIG_HZ=250
```

→ the 4 ms tick runs on all 20 CPUs forever: 20×250 = 5,000 ticks/s, matching the
measured **3,640 timer-broadcast + 1,580 arch_timer IRQs/s**. `menu` never predicts
>7 ms idle, so **`LPI-5`/`LPI-6` (7.2/7.6 ms exit latency) have usage = 0 on every
CPU** — only LPI-0/1/4 are ever entered. The SoC never reaches its deepest idle.

Fix: build the kernel with `CONFIG_NO_HZ_IDLE=y` (or `CONFIG_NO_HZ=y`).
This was the "cpuidle state availability on GB10" candidate in
`docs/surface-ultra-bringup-backlog.md`.

---

## 5. FEX x86_64 emulation (branch `fex-binfmt-fixes`)

All fixes live in `modules/nixos/hardware/fex/default.nix` (a `fexWrapper`
`runCommand` that binfmt_misc runs as the interpreter, setting env and exec'ing
`FEXInterpreter`).

### 5.1 The four bugs, in the order they bit

| # | symptom | cause | fix |
|---|---|---|---|
| 1 | every x86_64 exec → `ENOEXEC` | ELF magic had **8** padding zero bytes, `e_ident` needs **9**; `e_type`/`e_machine` shifted one byte → mask never matched | corrected magic + mask (both x86_64 and i686) |
| 2 | `sops` (Go) segfaults | Go's `SIGURG` async preemption corrupts guest state — FEX-Emu/FEX **#4131** and **#5810** (both open as of FEX 2612) | `GODEBUG=asyncpreemptoff=1` |
| 3 | `npm ci` (V8) nondeterministic CHECK failures (`fixed_size_above_fp … == result` / `CodeKindCanDeoptimize`) | FEX's half-barrier TSO emulation | `FEX_HalfBarrierTSOEnabled=0` (full barriers) |
| 4 | nixpkgs python envs can't find `site-packages` (`auto-patchelf: No module named 'elftools'`) | FEX's guest `execve` resets `argv[0]` → python `sys.prefix` = base python | `NIX_PYTHONPATH` for `*-env/bin/python*` + pass an exec fd via `FEX_EXECVEFD`/`FEX_EXECVEFD_PATH` (FEX only erases the extra `P`-flag argv when loaded with an fd) |

Notes:
- binfmt_misc needs a **real binary** as interpreter — a shell script gives `ENOEXEC`.
- With the `P` flag the kernel passes `[interp, binary, original_argv0, args…]`.
- `SMCChecks=full` did **not** help the V8 crash; `FEX_HalfBarrierTSOEnabled=0` did.
- FEX is **2.8× faster than qemu** on a real workload (x86_64 bash 200k loop: 1.78 s
  vs 5.04 s). qemu was removed again.

### 5.2 Verified
`hello` (x86_64), `sops --version`, a `python3.withPackages` env importing
`pyelftools`, and the `pi-coding-agent` / `ghidra` derivations all build.

### 5.3 The `BUILD_X86_ON_ARM` impure guard (uncommitted)

`modules/home/suites/ai/default.nix`, on `reaGhidraSrc`:

```nix
reaGhidraSrc = pkgs.ghidra-bin.overrideAttrs (old: {
  …
} // optionalAttrs (builtins.getEnv "BUILD_X86_ON_ARM" == "true") {
  NIX_PYTHONPATH = "${pkgs.python3Packages.pyelftools}/lib/python3.13/site-packages";
});
```

Same shape as the existing `BUILD_ARM_NATIVE` pattern: default (env unset) leaves a
native x86_64 build untouched; set the var (with `--impure`) when building the
x86_64 config on this aarch64 box.

```sh
BUILD_X86_ON_ARM=true nix build --impure .#nixosConfigurations.capstan1.config.system.build.toplevel
```

### 5.4 capstan1 build status

| step | status |
|---|---|
| `sops` (Go) | ✅ |
| `pi-coding-agent` (V8 / `npm ci`) | ✅ |
| `ghidra-12.1.4` | ✅ (with `BUILD_X86_ON_ARM`) |
| `linux-config-7.3.10` | ❌ |

**Open blocker** — `linux-config-7.3.10`:

```
*** Default configuration is based on 'x86_64_defconfig'
.config: Is a directory
*** Error during writing of the configuration.
make[3]: *** [scripts/kconfig/Makefile:95: defconfig] Error 1
```

`buildPhase` runs `make -C . O=build defconfig`. kconfig refuses to write
`.config` because a **directory** of that name exists under the build root.

Ruled out:
- kernel tarball (`44jdavp…-linux-7.3.10.tar.xz`) has no `build/` entries and no
  top-level `.config`;
- `buildPhase` / `makeFlags` / `buildRoot` look normal (`buildRoot` = `build`,
  make enters `/build/linux-7.3.10/build`);
- a faithful manual repro (`make O=build defconfig ARCH=x86_64 CC=<x86_64 gcc>`
  with the same flex/bison/binutils) **works** and writes `.config` as a 148 KB file;
- `--keep-failed` (sandboxed) left no build tree (`/tmp/nix-build-*` absent, chroot
  dir empty);
- `--keep-failed --option sandbox false` was still in **`patchShebangs`** after 31
  min (slow, not hung at the same place) and had to be killed.

**Next step**: build a modified copy of the kernel derivation whose `buildPhase`
does `ls -la $buildRoot` right before `make defconfig`, to see what that `.config`
actually is.

---

## 6. Quick commands

```sh
# diff the FEX work against main
cd ~/dotfiles && git diff main..fex-binfmt-fixes -- modules/nixos/hardware/fex/default.nix

# make the FEX fixes permanent (also picks up the uncommitted ai-module guard)
sudo nixos-rebuild switch --flake ~/dotfiles#surface-ultra

# build the x86_64 host config on this box
cd ~/dotfiles && BUILD_X86_ON_ARM=true nix build --impure .#nixosConfigurations.capstan1.config.system.build.toplevel

# push the loft patch (it only exists in /tmp)
cd /tmp/loft && git push origin fix/bulk-list-loop

# check the FEX binfmt entries
head -4 /proc/sys/fs/binfmt_misc/FEX-x86_64
```
