# Distributed Nix Build CI Spec (`k3s` + `loft` + Forgejo)

> Status: Draft specification (ready for agent implementation).
> Context: Built for the mixed `x86_64-linux` (`capstan1/2/3`) + `aarch64-linux` (DGX Spark `astrolabe`/`chronometer`/`octant`/`sextant` + `surface-ultra`) homelab running `k3s`, `loft` + Garage S3 (`s3-internal`), and planned `forgejo`.

## 1. Goals & Non-Goals

### Goals
- On push/schedule in **Forgejo**, evaluate the entire `dotfiles` flake into a **deduplicated DAG of unique derivations** (`.drv`s across all hosts, not per-host monolithic builds).
- Prune everything already present in **`cache.nixos.org`** or **Garage/Loft S3** using `loft` CLI (no wasted rebuilds).
- Dynamically dispatch ready derivations as **ephemeral `k3s` `Job` pods**, matching **native architecture first** (`x86_64` → `capstan*`, `aarch64` → DGX Sparks) and **live node RAM headroom**.
- Strictly cap pod memory/disk/priority so background CI **never OOM-kills or starves active LLM workloads** (e.g., `dsgb10_rank` at 96% GPU util on DGX Sparks).
- Every finished job **immediately pushes + signs** its output to Garage/Loft S3 so downstream jobs pull shared dependencies directly from S3 with **zero collation step**.
- Learn actual per-package **`memory.peak`** and **`duration_s`** over time and automatically **tier-bump & retry** on `OOMKilled`.

### Non-Goals
- **Automatic deploys:** this pipeline strictly warms the Garage/Loft binary cache. Host activations remain explicit.
- **Emulated heavy builds by default:** `binfmt`/FEX is too slow for large compiles (e.g., kernel builds take hours under FEX vs minutes natively). Native arch is always preferred; `binfmt` is an opt-in fallback only for small/rare derivations when no native node is available.

---

## 2. Architecture

```mermaid
flowchart TD
  FG["Forgejo Action\n(push / nightly / manual)"] --> EVAL["Stage 1: Eval & DAG\n(nix-eval-jobs, dedupe by drvPath)"]
  EVAL --> PRUNE["Stage 2: Cache Pruner\n(cache.nixos.org + loft CLI / Garage S3)"]
  PRUNE --> DB[("State DB\n(SQLite or Postgres)\nDAG + memory.peak history")]
  DB --> SCHED["Stage 3: DAG Scheduler\n(k3s Controller)"]
  METRICS["k8s Metrics API\n+ node annotations"] --> SCHED
  SCHED -->|"Job: x86_64 + tier"| CAP["capstan1/2/3\n(amd64 native)"]
  SCHED -->|"Job: aarch64 + tier"| DGX["astrolabe / chronometer / octant\n(arm64 native, strict MemLimit)\n(skip sextant if busy)"]
  CAP --> S3[("Garage / Loft S3\n(signed NARs + build logs)")]
  DGX --> S3
  S3 -. "pull shared deps" .-> CAP
  S3 -. "pull shared deps" .-> DGX
  S3 -. "status & telemetry" .-> DB
```

---

## 3. Existing Infrastructure Reused

| Piece | Current Setup |
|---|---|
| Binary cache | `loft` backed by Garage S3 (`s3-internal.taildeab2.ts.net:3900`) |
| Signing & S3 creds | `loft-puller-{access,secret}-key`, `loft-pusher-{access,secret}-key`, `loft-signing-key` (already managed via `sops-nix` in [loft/default.nix](file:///home/kylepzak/dotfiles/modules/nixos/suites/loft/default.nix)) |
| Orchestrator | `k3s` across `capstan1/2/3` (`amd64`) and DGX Sparks (`arm64`) |
| Observed Spark headroom (under `dsgb10_rank` 96% GPU) | `astrolabe`: 11 GiB free / 160G disk · `chronometer`: 12 GiB free / 114G disk · `octant`: 12 GiB free / 141G disk · `sextant`: 7.5 GiB free / 140G disk (also hosts `python` + `dsfront`) |

---

## 4. Pipeline & Component Design

### Stage 1: Eval & DAG Generator (`nix-eval-jobs`)
- Run `nix-eval-jobs` against every `nixosConfigurations.*` (and configured `packages.*` targets) for the target flake ref.
- Note: for `capstan`, evaluate native `x86_64` (without `CROSS_X86_KERNEL`); for DGX Sparks, evaluate native `aarch64` (`BUILD_ARM_NATIVE=true`).
- Extract the **full transitive closure** of `.drv`s (via `nix derivation show --recursive` or `nix-eval-jobs --workers ...`).
- Deduplicate by `drvPath`. For each unique node, store:
  ```json
  {
    "drv_path": "/nix/store/...-foo-1.0.drv",
    "pname": "foo",
    "version": "1.0",
    "system": "aarch64-linux",
    "input_drvs": ["/nix/store/...-bar.drv"],
    "outputs": { "out": "/nix/store/...-foo-1.0" },
    "required_features": [],
    "is_fod": false
  }
  ```

### Stage 2: Cache Pruner (`cache.nixos.org` + `loft` CLI)
- Batch-check all output paths against:
  1. `https://cache.nixos.org` (`HEAD /<hash>.narinfo`), and
  2. Garage/Loft S3 via **`loft` CLI** (e.g., `loft` query/check against `s3-internal`, no server dependency required).
- If **all** required outputs of a derivation exist in either cache:
  - Mark node `CACHED` (`DONE`) immediately.
  - Do **not** schedule it or pull its build-time-only `input_drvs` unless a downstream *uncached* derivation needs them.
- Output a pruned DAG of only uncached derivations + their remaining unresolved `input_drvs`.
- Nodes with `0` unresolved `input_drvs` immediately enter `READY`.

### Stage 3: Memory Tiers & Historical Estimator
Nix does not declare peak RAM per derivation. Use a 3-layer strategy:

| Tier | Memory Limit | CPU Limit | Typical Workloads | Allowed on Busy Sparks? |
|---|---:|---:|---|---|
| `tiny` | `1Gi` | `2` | scripts, configs, units, wrappers, symlinks | Yes (`astrolabe`/`chronometer`/`octant`) |
| `small` | `4Gi` | `4` | small Go/C/Python packages, fetchers | Yes (if free RAM ≥ `8Gi`) |
| `medium` | `6Gi` | `6` | medium C/C++/Rust crates | Yes (if free RAM ≥ `12Gi`, skip `sextant`) |
| `large` | `16Gi` | `8` | `linux-*`, `nvidia-*`, `bcachefs`, big crates | `capstan*` / off-peak / `surface-ultra` |
| `huge` | `32Gi+` | `12–20` | full ArtCraft workspaces, LTO links, LLVM/rustc | `capstan*` / off-peak / `surface-ultra` |

1. **Seed rules** (when no history exists): match `pname` regexes (`^linux-[0-9]`, `^nvidia-`, `rustc`, `llvm`, `clang`, `*craft` → `large`/`huge`; `*-vendor-*`, `source`, `*.drv` fetchers → `small`; default `medium` or `small` for trivial builders).
2. **History lookup:** key by `(pname, system)` in SQLite/Postgres:
   - `est_bytes = max(last_3_memory_peak_bytes) * 1.25` (rounded up to next tier).
   - Also track `avg_duration_s` for shortest-remaining / critical-path scheduling.
3. **Automatic OOM bump:** if a pod terminates with `reason: OOMKilled` (exit `137`), record failure, bump tier (`tiny → small → medium → large → huge`), and re-queue up to `max_tier`. If it OOMs at `huge`, mark `FAILED (OOM_MAX_TIER)`.

### Stage 4: DAG Scheduler (`k3s` Controller)
- Single lightweight controller process (Go or Rust/Python) running inside `k3s` (or triggered by Forgejo for a run):
  1. Polls **Kubernetes Metrics API** (`nodes.metrics.k8s.io`) for live memory usage per node.
  2. Computes `headroom = allocatable - live_used - static_reserve` per node.
     - Example node labels/annotations:
       - `loft-ci/enabled: "true"`
       - `loft-ci/reserve-memory: "8Gi"` (hard safety buffer above live usage for LLM bursts on Sparks)
       - `loft-ci/max-tier: "medium"` (prevents `large`/`huge` from landing on busy Sparks)
       - `loft-ci/allow-binfmt: "false"` (default `false`; opt-in fallback only)
  3. **Placement order:**
     - Native arch (`kubernetes.io/arch`: `amd64` for `x86_64-linux`, `arm64` for `aarch64-linux`) with sufficient `headroom >= tier.memory_limit`.
     - Prefer nodes with higher `headroom` and lower active CI job count (1–2 jobs per Spark max).
     - `sextant` defaults to `loft-ci/enabled: "false"` (or `max-tier: "tiny"`) while running `dsfront` + `python`.
     - **Optional `binfmt` fallback:** only if `tier <= small`, `allow_binfmt` is explicitly set, and a derivation has been `READY` with zero eligible native nodes for `> binfmt_wait_timeout` (e.g., `15m`). Never fall back for `linux-*`, `rustc`, `llvm`, or `large`/`huge`.
  4. Creates one ephemeral `batch/v1` `Job` per dispatched `.drv` (`backoffLimit: 0`, `ttlSecondsAfterFinished: 300`).
  5. Watches Job completion:
     - `Succeeded` → mark `DONE`, ingest `result.json` (`memory.peak`, `duration_s`), unlock newly `READY` dependents.
     - `OOMKilled` → bump tier, re-queue.
     - Other failure → mark `FAILED`, mark transitive dependents `BLOCKED` (unrelated branches keep building!).

---

## 5. Ephemeral Worker Pod Contract

Each `Job` pod runs a minimal Nix + `loft` runner image:

- **Scheduling & QoS:**
  - `priorityClassName: loft-ci-low` (value e.g. `-1000`, strictly below all cluster/LLM workloads so k8s evicts/OOM-kills build pods first).
  - `resources.requests.memory == resources.limits.memory == tier.memory_limit` (predictable scheduling).
  - `emptyDir` mounted on `/nix/store-scratch` (or overlay) with `sizeLimit` (e.g. `15Gi` on Sparks given `82–87%` disk utilization).
  - `restartPolicy: Never`.
- **Secrets (via k8s `Secret` provisioned from `sops-nix`):**
  - Garage/Loft puller + pusher AWS credentials + `loft-signing-key`.
- **Execution steps inside pod:**
  1. Fetch the `.drv` (and closure metadata) from the run's artifact/S3 bucket (or shared PVC/HTTP endpoint).
  2. Configure Nix substituters: `cache.nixos.org` + `s3-internal` Garage/Loft bucket (so deps built by sibling jobs moments ago are pulled straight from S3!).
  3. Build **one** derivation: `nix build --no-link <drvPath>^*` (with `cores = tier.cpu_limit`, `max-jobs = 1`).
  4. Capture peak memory from `/sys/fs/cgroup/memory.peak` (cgroup v2) and elapsed wall time.
  5. Sign and push built output(s) immediately to Garage/Loft S3 via **`loft`** (or `nix copy --to s3://...`).
  6. Upload build log (on failure, or always compressed) to `s3://<bucket>/ci-logs/<run-id>/<drv-hash>.log.zst`.
  7. Write `result.json` (status, exit code, `memory_peak_bytes`, `duration_s`, `outputs`, `log_url`) to termination message / S3 so the controller ingests it cleanly.

> **Security note:** Use a dedicated `loft-ci` namespace with minimal RBAC (controller creates/watches `Jobs` and reads `nodes`/`metrics` only). Do **not** grant build pods privileged host access or host `/nix/store` write mounts.

---

## 6. State Schema (Minimal)

- **`runs`**: `run_id`, `flake_ref`, `commit_sha`, `created_at`, `status`, `total_drvs`, `cached_drvs`, `done_drvs`, `failed_drvs`
- **`jobs`**: `run_id`, `drv_path`, `pname`, `system`, `tier`, `status` (`CACHED`/`PENDING`/`READY`/`RUNNING`/`DONE`/`FAILED`/`BLOCKED`), `attempts`, `oom_retries`, `node`, `started_at`, `finished_at`, `memory_peak_bytes`, `duration_s`, `log_url`
- **`deps`**: `(run_id, drv_path, input_drv_path)`
- **`history`**: `(pname, system)` → `max_memory_peak_bytes`, `p95_memory_peak_bytes`, `avg_duration_s`, `sample_count`, `updated_at`

---

## 7. Forgejo Integration

- Trigger on: `push` to `main`, nightly cron, and `workflow_dispatch` (with optional host filter).
- Workflow job does **not** build packages itself — it only:
  1. Checks out the commit, runs Stage 1 (`nix-eval-jobs`) + Stage 2 (`loft` / `cache.nixos.org` pruner).
  2. Submits the pruned DAG JSON to the scheduler API (with `run_id` + `commit_sha`).
  3. Streams progress / polls until terminal state, printing a clean summary table (cached / built / failed / blocked / top memory peaks) and linking any failed `.log.zst` files.

---

## 8. Phased Implementation Plan

1. **Phase 1 — DAG Eval + Cache Pruner CLI (`loft-ci eval`):**
   - Standalone CLI that runs `nix-eval-jobs` on `dotfiles`, deduplicates `.drv`s, filters via `cache.nixos.org` + `loft` CLI, and writes `dag.json`.
   - Acceptance: running against `dotfiles` prints total unique derivations, cached count, and delta count per arch (`x86_64-linux` / `aarch64-linux`).
2. **Phase 2 — Ephemeral Worker Image & Single-Job Runner:**
   - Nix-built container image (`nix` + `loft` + `zstd` + cgroup `memory.peak` reporter) deployed as a manual `k3s` `Job` test for one `x86_64` and one `aarch64` leaf derivation.
   - Acceptance: pulls inputs from `cache.nixos.org` + Garage/Loft, builds, signs & pushes output, records `memory.peak`, cleans up `emptyDir`.
3. **Phase 3 — DAG Scheduler Controller (Native Arch + Static Tiers):**
   - SQLite-backed controller in `k3s` dispatching `READY` jobs using `PriorityClass: loft-ci-low`, static `reserve-memory`, and `max-tier` node annotations.
   - Acceptance: completes a multi-level DAG end-to-end with sibling jobs pulling each other's outputs from Garage/Loft S3, while `dsgb10_rank` stays unaffected.
4. **Phase 4 — `memory.peak` Learning + Auto OOM-Bump + Live Metrics:**
   - Wire `nodes.metrics.k8s.io` live headroom, persist `history`, auto-bump exit `137` up one tier.
   - Acceptance: deliberately under-tiering a test derivation triggers `OOMKilled` → auto-bump → success, and the next run selects the bumped tier immediately.
5. **Phase 5 — Forgejo Action + Optional `binfmt` Fallback:**
   - Add `.forgejo/workflows/build-cache.yaml` calling `loft-ci eval` + submit API.
   - Add opt-in `binfmt` fallback gate (`allow_binfmt`, `tier <= small`, wait timeout).
   - Bonus observability: expose Prometheus metrics (`/metrics`: queue depth, build duration, OOM retries, cache hit rate) for existing Alloy/Grafana stack.

---

## 9. Open Decisions (Resolve Before Phase 3)
1. **State store:** single SQLite file on a small `ReadWriteOnce` PVC (simplest) vs existing cluster Postgres?
2. **`.drv` transport:** push `.drv` tar/store closures to a scratch prefix in Garage S3 vs serve from a read-only `nix-serve` pod inside `k3s`?
3. **Spark disk safety:** set a periodic GC or use `emptyDir` per pod (purely ephemeral — recommended, zero persistent disk growth on the 82–87%-full NVMe drives!).
4. **`capstan` kernel:** once this exists, `capstan`'s custom `linux-7.3.10` kernel builds natively on `capstan1/2/3` (`tier: large`), retiring the need for FEX or `CROSS_X86_KERNEL=true` for CI builds.
