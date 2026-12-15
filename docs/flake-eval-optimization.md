# Dotfiles Flake Evaluation Speedup & Overhaul Notes

**Observed baseline (2026-12-14, Surface Laptop Ultra `aarch64-linux`):**
- **Evaluator:** `lix 2.94.3` (`eval-cache = true`, `max-jobs = 20`)
- **Eval cost on dirty/changed tree:** ~2–3 minutes, ~11.6 GB RSS for `nixosConfigurations.surface-ultra`.

---

## Measured Bottlenecks

1. **Large tracked files inside the main flake tree**
   - `sensitive/slu-firmware.enc.yaml` is **41 MB** (plus `docs/sleepstudy-report.html` at 1.4 MB).
   - Whenever the git tree is dirty (or any file changes), Nix re-copies and re-hashes the entire repo into `/nix/store/...-source`.
2. **Import-From-Derivation (IFD) during eval**
   - `modules/common/encrypted/default.nix` (`decryptSopsFile`) calls `builtins.readFile` on a `pkgs.runCommand` (`sops -d`).
   - IFD forces evaluation to block on realization and breaks pure eval parallelism/caching.
3. **`snowfall-lib` + full module/overlay graph**
   - Snowfall auto-imports all `modules/`, `packages/`, `homes/`, and `systems/` across architectures, and `eval-cache` invalidates the entire `nixosConfigurations.<host>` tree whenever the flake `narHash` changes.
4. **Multiple `nixpkgs` / Home Manager instantiations**
   - Any overlay or non-global `home-manager.useGlobalPkgs` forces `nixpkgs` to be evaluated more than once.

---

## Candidate Solutions (for a future overhaul)

### Quick Wins (no architecture change)
- **Split large binary blobs out of `~/dotfiles`:** Move `sensitive/slu-firmware.enc.yaml` (41 MB NPU/HiFi5 blobs) to a dedicated flake input or out-of-tree store path; keep only the 257 KB `nvCCU.img` and 124 KB `slu-rt1320.enc.yaml` in-repo (or also in a separate `slu-blobs` flake).
- **Keep `~/dotfiles` git-clean** (or use `--impure` / dedicated dev inputs) so `git+file://` hits the cached store tree when iterating on sub-flakes like `nixos-on-arm`.

### Structural Overhaul (ground-up redesign)
- **Eliminate `decryptSopsFile` IFD:** Replace build-time `builtins.readFile (runCommand "decrypt-sops" ...)` with runtime `sops.secrets` templates/files, or move non-secret host metadata (IPs, ports, host lists) into plain Nix attrs instead of `sensitive.enc.yaml`.
- **Replace `snowfall-lib` with explicit, minimal per-host imports** (or `flake-parts` with lazy per-host modules) so evaluating one host doesn't walk unrelated hosts, Darwin/WSL/VM modules, or unused overlays.
- **Verify `home-manager.useGlobalPkgs = true` and minimize `nixpkgs.overlays`** so `nixpkgs` is evaluated once per system.
- **Profile with Lix:** Run `nix eval --option trace-function-calls true` or `nix-eval-jobs` / `lix` profiler (`GC_PRINT_STATS=1`) to identify the exact modules/overlays consuming the 11.6 GB heap and 2–3 min CPU time.
