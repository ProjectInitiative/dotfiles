/**
 * Dynamic thinking-level discovery for the dgx-spark LiteLLM routes.
 *
 * `dgx-spark` is a stable alias in front of a wildcard deployment
 * (`dgx-spark/*`) whose resident model changes with the Conductor lane
 * (DeepSeek-V4.1-Flash-1214, -1017, original V4.1, GLM-5.3, Amazon-Ergo, ...).
 * Each resident has its own effort ladder, and omp's pinned LiteLLM discovery
 * carries no reasoning metadata (`/model/info` returns null for every
 * `supports_*_reasoning_effort` flag), so a static `modelOverrides.thinking`
 * goes stale the moment the resident swaps.
 *
 * This extension discovers the live resident from `GET /v1/models`
 * (`dgx-spark/<live-id>`), probes the alias with `reasoning_effort` values
 * (`max_tokens: 1`, serial, like pi's DEC-0067 probe), canonicalises the
 * ladder from the known engine encodings, caches the result per
 * `baseUrl|live-id`, and patches the in-memory model objects that omp's
 * picker and request builder read.
 *
 * Static `modelOverrides` in Nix stay as the pre-probe baseline (and for
 * `omp models ai`, which does not load extensions).
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { getAgentDir } from "@earendil-works/pi-coding-agent";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

// ─── Types ──────────────────────────────────────────────────────────────────

type Effort = "minimal" | "low" | "medium" | "high" | "xhigh" | "max";

interface ModelLike {
  provider: string;
  id: string;
  api?: unknown;
  baseUrl?: unknown;
  reasoning?: unknown;
  thinking?: unknown;
  compat?: Record<string, unknown>;
  contextWindow?: unknown;
  maxTokens?: unknown;
  input?: unknown;
}

interface KeyAndHeaders {
  ok?: boolean;
  apiKey?: unknown;
  headers?: unknown;
}

interface ModelRegistryLike {
  find?: (provider: string, id: string) => ModelLike | undefined;
  getAll?: () => ModelLike[];
  getProviderBaseUrl?: (provider: string) => string | undefined;
  getApiKeyAndHeaders?: (model: ModelLike) => Promise<KeyAndHeaders>;
}

interface ExtensionCtx {
  modelRegistry?: unknown;
  model?: ModelLike;
}

interface Ladder {
  efforts: Effort[];
  defaultLevel: Effort;
  off: "none-effort" | "lowest-effort";
}

interface CacheEntry extends Ladder {
  checkedAt: number;
}

interface LiveInfo {
  liveId: string;
  contextWindow?: number;
  maxTokens?: number;
}

type ProbeVerdict = "ok" | "rejected" | "inconclusive";

// ─── Constants ──────────────────────────────────────────────────────────────

const DGX_ALIAS = "dgx-spark";
const DGX_PREFIX = "dgx-spark/";

/** omp's standard effort vocabulary, ascending. `minimal` is never offered from a probe. */
const STANDARD_EFFORTS: readonly Effort[] = [
  "low",
  "medium",
  "high",
  "xhigh",
  "max",
];

const CACHE_FILE = "dgx-spark-thinking.json";
const CACHE_TTL_MS = 7 * 24 * 60 * 60 * 1000;
const LIVE_ID_TTL_MS = 60 * 1000;
const HTTP_TIMEOUT_MS = 15_000;

const FALLBACK_LADDER: Ladder = {
  efforts: ["low", "high", "max"],
  defaultLevel: "high",
  off: "none-effort",
};

const DEFAULT_CONTEXT_WINDOW = 1_048_576;
const DEFAULT_MAX_TOKENS = 32_768;

// ─── Small helpers ──────────────────────────────────────────────────────────

function asCtx(value: unknown): ExtensionCtx {
  if (!value || typeof value !== "object") return {};
  return value as ExtensionCtx;
}

function asRegistry(value: unknown): ModelRegistryLike | undefined {
  if (!value || typeof value !== "object") return undefined;
  return value as ModelRegistryLike;
}

function isDgxModel(id: string): boolean {
  return id === DGX_ALIAS || id.startsWith(DGX_PREFIX);
}

function isEffort(value: unknown): value is Effort {
  return (
    typeof value === "string" &&
    (STANDARD_EFFORTS as readonly string[]).includes(value)
  );
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

function asString(value: unknown): string | undefined {
  return typeof value === "string" && value.length > 0 ? value : undefined;
}

function asPositiveInt(value: unknown): number | undefined {
  return typeof value === "number" && Number.isFinite(value) && value > 0
    ? Math.floor(value)
    : undefined;
}

function truncateBaseUrl(baseUrl: string): string {
  return baseUrl.replace(/\/+$/, "");
}

/** Known native tiers per engine encoding (see ds41f encoding.rs / GLM comment). */
function knownLadder(liveId: string): readonly Effort[] | undefined {
  const id = liveId.toLowerCase();
  if (
    id.includes("deepseek-v4.1-flash-1214") ||
    id.includes("deepseek-v4.1-flash-1017")
  ) {
    return ["low", "high", "max"];
  }
  if (id.includes("deepseek-v4.1-flash")) {
    return ["low", "high", "xhigh", "max"];
  }
  if (id.includes("glm-5.3") || id.includes("glm5")) {
    return ["low", "high", "max"];
  }
  if (id.includes("kimi-k3") || id.includes("kimi_k3")) {
    return ["low", "high", "max"];
  }
  return undefined;
}

function pickDefault(efforts: readonly Effort[]): Effort {
  if (efforts.includes("high")) return "high";
  return efforts[Math.floor((efforts.length - 1) / 2)] ?? "high";
}

function clampToLadder(ladder: Ladder, requested: string): string {
  if (requested === "off")
    return ladder.off === "none-effort" ? "none" : ladder.efforts[0];
  if (requested === "none") {
    return ladder.off === "none-effort" ? "none" : ladder.efforts[0];
  }
  const order: readonly Effort[] = [
    "minimal",
    "low",
    "medium",
    "high",
    "xhigh",
    "max",
  ];
  const wantedIndex = order.indexOf(requested as Effort);
  if (wantedIndex < 0) return requested;
  let chosen: Effort | undefined;
  for (const effort of ladder.efforts) {
    if (order.indexOf(effort) > wantedIndex) break;
    chosen = effort;
  }
  return chosen ?? ladder.efforts[0];
}

// ─── Cache (disk) ───────────────────────────────────────────────────────────

function cachePath(): string {
  try {
    return join(getAgentDir(), CACHE_FILE);
  } catch {
    return join(process.env.HOME ?? "", ".omp", "agent", CACHE_FILE);
  }
}

function readCache(): Record<string, CacheEntry> {
  try {
    const path = cachePath();
    if (!existsSync(path)) return {};
    const parsed: unknown = JSON.parse(readFileSync(path, "utf-8"));
    if (!isRecord(parsed)) return {};
    const out: Record<string, CacheEntry> = {};
    for (const [key, raw] of Object.entries(parsed)) {
      if (!isRecord(raw)) continue;
      const efforts = Array.isArray(raw.efforts)
        ? raw.efforts.filter(isEffort)
        : [];
      if (efforts.length === 0) continue;
      const defaultLevel =
        isEffort(raw.defaultLevel) && efforts.includes(raw.defaultLevel)
          ? raw.defaultLevel
          : pickDefault(efforts);
      const off = raw.off === "lowest-effort" ? "lowest-effort" : "none-effort";
      const checkedAt = typeof raw.checkedAt === "number" ? raw.checkedAt : 0;
      out[key] = { efforts, defaultLevel, off, checkedAt };
    }
    return out;
  } catch {
    return {};
  }
}

function writeCacheEntry(key: string, entry: CacheEntry): void {
  try {
    const cache = readCache();
    cache[key] = entry;
    writeFileSync(cachePath(), JSON.stringify(cache, null, 2));
  } catch {
    // Best-effort cache: a read-only agent dir must not break the session.
  }
}

// ─── HTTP ───────────────────────────────────────────────────────────────────

function authHeaders(
  apiKey: unknown,
  headers: unknown,
): Record<string, string> {
  const out: Record<string, string> = {};
  if (isRecord(headers)) {
    for (const [k, v] of Object.entries(headers)) {
      if (typeof v === "string") out[k] = v;
    }
  }
  if (
    typeof apiKey === "string" &&
    apiKey.length > 0 &&
    apiKey !== "N/A" &&
    apiKey !== "placeholder"
  ) {
    out["Authorization"] = `Bearer ${apiKey}`;
  }
  return out;
}

async function discoverLive(
  baseUrl: string,
  headers: Record<string, string>,
  registry: ModelRegistryLike,
  provider: string,
): Promise<LiveInfo> {
  let liveId: string | undefined;
  let contextWindow: number | undefined;
  let maxTokens: number | undefined;

  try {
    const res = await fetch(`${truncateBaseUrl(baseUrl)}/models`, {
      headers: { Accept: "application/json", ...headers },
      signal: AbortSignal.timeout(HTTP_TIMEOUT_MS),
    });
    if (res.ok) {
      const body: unknown = await res.json();
      const data = isRecord(body) && Array.isArray(body.data) ? body.data : [];
      for (const raw of data) {
        if (!isRecord(raw)) continue;
        const id = asString(raw.id);
        if (!id) continue;
        if (id.startsWith(DGX_PREFIX)) {
          const suffix = id.slice(DGX_PREFIX.length);
          if (suffix && !liveId) liveId = suffix;
        } else if (id === DGX_ALIAS) {
          contextWindow = asPositiveInt(raw.max_input_tokens) ?? contextWindow;
          maxTokens = asPositiveInt(raw.max_output_tokens) ?? maxTokens;
        }
      }
    }
  } catch {
    // Fall through to the registry's discovered ids.
  }

  if (!liveId) {
    const discovered = (registry.getAll?.() ?? []).find(
      (m) =>
        m.provider === provider &&
        typeof m.id === "string" &&
        m.id.startsWith(DGX_PREFIX),
    );
    if (discovered) liveId = discovered.id.slice(DGX_PREFIX.length);
  }

  const alias = registry.find?.(provider, DGX_ALIAS);
  contextWindow =
    contextWindow ??
    asPositiveInt(alias?.contextWindow) ??
    DEFAULT_CONTEXT_WINDOW;
  maxTokens =
    maxTokens ?? asPositiveInt(alias?.maxTokens) ?? DEFAULT_MAX_TOKENS;

  return { liveId: liveId ?? "unknown", contextWindow, maxTokens };
}

async function probeEffort(
  baseUrl: string,
  headers: Record<string, string>,
  effort: string,
): Promise<ProbeVerdict> {
  try {
    const res = await fetch(`${truncateBaseUrl(baseUrl)}/chat/completions`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Accept: "application/json",
        ...headers,
      },
      body: JSON.stringify({
        model: DGX_ALIAS,
        messages: [{ role: "user", content: "hi" }],
        max_tokens: 1,
        stream: false,
        reasoning_effort: effort,
      }),
      signal: AbortSignal.timeout(HTTP_TIMEOUT_MS),
    });
    if (res.ok) {
      // LiteLLM can return 200 with an error envelope for upstream failures.
      try {
        const body: unknown = await res.json();
        if (isRecord(body) && body.error !== undefined) return "rejected";
      } catch {
        // Non-JSON 2xx is still an accepted generation.
      }
      return "ok";
    }
    // 400/404/422 are capability rejections (an unknown effort or an
    // unproxied model). 401/403/429 and 5xx are transport/auth/load failures:
    // inconclusive, so they must not shrink the ladder or poison the cache.
    if (res.status === 400 || res.status === 404 || res.status === 422)
      return "rejected";
    return "inconclusive";
  } catch {
    return "inconclusive";
  }
}

// ─── Ladder resolution ──────────────────────────────────────────────────────

async function resolveLadder(
  baseUrl: string,
  headers: Record<string, string>,
  liveId: string,
): Promise<Ladder> {
  const key = `${truncateBaseUrl(baseUrl)}|${liveId}`;
  const cached = readCache()[key];
  if (cached && Date.now() - cached.checkedAt < CACHE_TTL_MS) {
    return {
      efforts: cached.efforts,
      defaultLevel: cached.defaultLevel,
      off: cached.off,
    };
  }

  const known = knownLadder(liveId);
  const candidates = known ?? STANDARD_EFFORTS;
  const accepted: Effort[] = [];
  const rejected: Effort[] = [];
  let inconclusive = false;

  for (const effort of candidates) {
    const verdict = await probeEffort(baseUrl, headers, effort);
    if (verdict === "ok") accepted.push(effort);
    else if (verdict === "rejected") rejected.push(effort);
    else inconclusive = true;
  }

  let efforts: Effort[];
  if (known) {
    // Known native tiers win over probe-only aliases (medium/xhigh collapse to 75
    // on 1214/1017). Drop only tiers the probe explicitly rejected; an
    // inconclusive probe keeps the known tier instead of shrinking the ladder.
    efforts = known.filter((effort) => !rejected.includes(effort));
    if (efforts.length === 0) efforts = [...known];
  } else if (accepted.length > 0) {
    efforts = accepted;
  } else if (inconclusive) {
    return FALLBACK_LADDER;
  } else {
    efforts = [...FALLBACK_LADDER.efforts];
  }

  const offVerdict = await probeEffort(baseUrl, headers, "none");
  if (offVerdict === "inconclusive") inconclusive = true;
  const off: Ladder["off"] =
    offVerdict === "rejected" ? "lowest-effort" : "none-effort";
  const ladder: Ladder = { efforts, defaultLevel: pickDefault(efforts), off };

  if (!inconclusive && liveId !== "unknown") {
    writeCacheEntry(key, { ...ladder, checkedAt: Date.now() });
  }
  return ladder;
}

// ─── Patching ───────────────────────────────────────────────────────────────

function patchModel(model: ModelLike, ladder: Ladder, live: LiveInfo): void {
  model.reasoning = true;
  model.thinking = {
    mode: "effort",
    efforts: [...ladder.efforts],
    defaultLevel: ladder.defaultLevel,
  };
  model.compat = {
    ...(model.compat ?? {}),
    supportsReasoningEffort: true,
    reasoningDisableMode: ladder.off,
    omitReasoningEffort: false,
    maxTokensField: "max_tokens",
    supportsDeveloperRole: false,
  };
  if (model.api !== "openai-completions") model.api = "openai-completions";
  if (live.contextWindow !== undefined)
    model.contextWindow = live.contextWindow;
  if (live.maxTokens !== undefined) model.maxTokens = live.maxTokens;
}

function ladderMatches(model: ModelLike, ladder: Ladder): boolean {
  const thinking = isRecord(model.thinking) ? model.thinking : undefined;
  const efforts =
    thinking && Array.isArray(thinking.efforts) ? thinking.efforts : [];
  const compat = model.compat ?? {};
  return (
    model.reasoning === true &&
    model.api === "openai-completions" &&
    efforts.length === ladder.efforts.length &&
    ladder.efforts.every((e, i) => efforts[i] === e) &&
    thinking?.defaultLevel === ladder.defaultLevel &&
    compat.supportsReasoningEffort === true &&
    compat.reasoningDisableMode === ladder.off &&
    compat.omitReasoningEffort === false
  );
}

// ─── Per-session state ──────────────────────────────────────────────────────

const liveCache = new Map<string, { info: LiveInfo; at: number }>();
const ladderCache = new Map<string, Ladder>();
const inflight = new Map<string, Promise<void>>();
let lastLogged = "";

async function ensure(
  ctx: ExtensionCtx,
  pi: ExtensionAPI,
): Promise<Ladder | undefined> {
  const registry = asRegistry(ctx.modelRegistry);
  if (!registry?.getAll) return undefined;

  const all = registry.getAll();
  const dgxModels = all.filter(
    (m) => typeof m.id === "string" && isDgxModel(m.id),
  );
  if (dgxModels.length === 0) return undefined;

  const providers = new Set(dgxModels.map((m) => m.provider));
  const active =
    ctx.model && isDgxModel(ctx.model.id) && providers.has(ctx.model.provider)
      ? ctx.model
      : undefined;
  const provider =
    active?.provider ?? (providers.has("ai") ? "ai" : [...providers][0]);
  if (!provider) return undefined;

  // Fast path: every hook (before_agent_start runs per prompt) calls ensure;
  // once the ladder is fresh and every model already matches, do no I/O.
  const cachedLadder = ladderCache.get(provider);
  if (cachedLadder && dgxModels.every((m) => ladderMatches(m, cachedLadder))) {
    const baseKey = truncateBaseUrl(
      asString(
        registry.find?.(provider, DGX_ALIAS)?.baseUrl ??
          registry.getProviderBaseUrl?.(provider),
      ) ?? "",
    );
    const live = liveCache.get(baseKey);
    if (live && Date.now() - live.at < LIVE_ID_TTL_MS) {
      return cachedLadder;
    }
  }

  const runKey = provider;
  const existing = inflight.get(runKey);
  if (existing) {
    await existing;
    return ladderCache.get(runKey);
  }

  const task = (async () => {
    const alias =
      registry.find?.(provider, DGX_ALIAS) ??
      dgxModels.find((m) => m.provider === provider && m.id === DGX_ALIAS);
    const baseUrl =
      asString(alias?.baseUrl) ??
      registry.getProviderBaseUrl?.(provider) ??
      asString(dgxModels.find((m) => m.provider === provider)?.baseUrl);
    if (!baseUrl) return;

    let keyAndHeaders: KeyAndHeaders = {};
    if (alias && registry.getApiKeyAndHeaders) {
      try {
        keyAndHeaders = await registry.getApiKeyAndHeaders(alias);
      } catch {
        keyAndHeaders = {};
      }
    }
    const headers = authHeaders(keyAndHeaders.apiKey, keyAndHeaders.headers);

    const baseKey = truncateBaseUrl(baseUrl);
    let live = liveCache.get(baseKey);
    if (!live || Date.now() - live.at >= LIVE_ID_TTL_MS) {
      const info = await discoverLive(baseUrl, headers, registry, provider);
      live = { info, at: Date.now() };
      liveCache.set(baseKey, live);
    }

    const ladder = await resolveLadder(baseUrl, headers, live.info.liveId);
    ladderCache.set(provider, ladder);

    let changed = false;
    for (const model of dgxModels) {
      if (!providers.has(model.provider)) continue;
      if (!ladderMatches(model, ladder)) changed = true;
      patchModel(model, ladder, live.info);
    }

    const summary = `${live.info.liveId} efforts=${ladder.efforts.join(",")} default=${ladder.defaultLevel} off=${ladder.off}`;
    if (changed || summary !== lastLogged) {
      lastLogged = summary;
      console.log(`[dgx-spark-thinking] ${provider}: ${summary}`);
    }

    // A narrowed ladder must re-clamp the session's current level, or the next
    // request throws "Thinking effort X is not supported". With no concrete
    // level (plain discovery, no static override), adopt the model default so
    // the wire request carries an explicit reasoning_effort.
    const current = pi.getThinkingLevel();
    if (typeof pi.setThinkingLevel === "function") {
      const target =
        typeof current === "string" && current.length > 0
          ? current
          : ladder.defaultLevel;
      try {
        pi.setThinkingLevel(target);
      } catch {
        // Older omp without setThinkingLevel: nothing else to do.
      }
    }
  })();

  inflight.set(runKey, task);
  try {
    await task;
  } finally {
    inflight.delete(runKey);
  }
  return ladderCache.get(provider);
}

// ─── Extension entry ────────────────────────────────────────────────────────

export default function (pi: ExtensionAPI) {
  pi.on("session_start", async (_event: unknown, ctx: unknown) => {
    await ensure(asCtx(ctx), pi);
  });

  pi.on("model_changed", async (_event: unknown, ctx: unknown) => {
    await ensure(asCtx(ctx), pi);
  });

  pi.on("before_agent_start", async (_event: unknown, ctx: unknown) => {
    await ensure(asCtx(ctx), pi);
  });

  // Safety net for a registry refresh that replaced model instances after the
  // hooks above ran: patch the live model and clamp a stale wire effort.
  pi.on("before_provider_request", async (event: unknown, ctx: unknown) => {
    const c = asCtx(ctx);
    const model = c.model;
    if (!model || !isDgxModel(model.id)) return undefined;

    const registry = asRegistry(c.modelRegistry);
    const ladder = ladderCache.get(model.provider) ?? (await ensure(c, pi));
    if (!ladder) return undefined;

    const registered = registry?.find?.(model.provider, model.id);
    if (registered && !ladderMatches(registered, ladder)) {
      patchModel(registered, ladder, { liveId: "cached" });
    }
    if (!ladderMatches(model, ladder)) {
      patchModel(model, ladder, { liveId: "cached" });
    }

    const payload =
      isRecord(event) && isRecord(event.payload) ? event.payload : undefined;
    if (!payload) return undefined;
    const wire = payload.reasoning_effort;
    if (typeof wire !== "string") return undefined;

    const allowed: string[] = [...ladder.efforts];
    if (ladder.off === "none-effort") allowed.push("none");
    if (allowed.includes(wire)) return undefined;

    const replacement = clampToLadder(ladder, wire);
    if (replacement === wire) return undefined;
    return { ...payload, reasoning_effort: replacement };
  });
}
