/**
 * Remote Provider Discovery Extension
 *
 * Auto-discovers models from remote OpenAI-compatible providers at startup.
 * Reads provider configs from ~/.pi/agent/models.json — any provider with
 * a baseUrl/api set but no models list gets models discovered dynamically
 * via GET /v1/models.
 *
 * API keys are handled via pi's /login — no need to store them in config.
 *
 * Thinking levels. A server that takes `reasoning_effort` decides which
 * effort names it accepts, and a level it does not accept is a hard 400 —
 * including on pi's own background calls such as compaction. Levels are
 * resolved per model in this order:
 *
 * 1. Provider config, when it pins them:
 *    `thinkingLevelMap` (pi's map verbatim), or `thinkingLevels` (list of pi
 *    level names) plus optional `thinkingOffValue` (default "none").
 * 2. LiteLLM `/model/info`, which carries per-level effort flags.
 * 3. A probe of `/v1/chat/completions` on loopback servers, cached for a week
 *    in ~/.pi/agent/thinking-levels.json. Opt in remotely with
 *    `probeThinkingLevels = true`, opt out anywhere with `false`.
 * 4. The conservative table (off through high) when nothing else is known.
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { join } from "node:path";
import { getAgentDir } from "@earendil-works/pi-coding-agent";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { execSync } from "node:child_process";
import { URL } from "node:url";
/** Providers that support -flex variants (NeuralWatt) */
const FLEX_PROVIDERS = new Set(["neuralwatt"]);

/** Pi's thinking levels, canonical order. */
const PI_THINKING_LEVELS = [
  "off",
  "minimal",
  "low",
  "medium",
  "high",
  "xhigh",
  "max",
] as const;

/** Efforts that ask the model to think; each is probed on its own. */
const PROBE_THINKING_EFFORTS = ["low", "medium", "high", "xhigh", "max"];

/** Efforts that mean "no thinking"; the first one accepted maps pi's `off` */
const PROBE_OFF_EFFORTS = ["none", "minimal", "no_think", "off"];

/** How long a probed level table stays fresh. */
const EFFORT_CACHE_TTL_MS = 7 * 24 * 60 * 60 * 1000;

/** Budget for a single probe request, which generates one token at most. */
const PROBE_TIMEOUT_MS = 20_000;

/** Levels a server accepts, as recorded in the probe cache. */
type ThinkingProbe = {
  /** Accepted thinking efforts, e.g. ["low", "medium", "xhigh"]. */
  efforts: string[];
  /** Accepted effort that disables thinking, or null when none was found. */
  off: string | null;
  /** Epoch milliseconds of the probe. */
  checkedAt: number;
};

/**
 * Resolve an API key for a provider, checking multiple sources in order:
 * 1. The provider config value from models.json — including pi's "!command"
 *    form, which the extension reads raw (pi only resolves it in its own
 *    request path, not here). Command failure or empty output falls through.
 * 2. Auth.json (stored by /login)
 * 3. Environment variable named `<PROVIDER>_API_KEY` (uppercased)
 */
function resolveApiKey(
  providerName: string,
  configKey: string | undefined,
): string | undefined {
  if (configKey && configKey !== "placeholder") {
    if (configKey.startsWith("!")) {
      try {
        const out = execSync(configKey.slice(1), {
          encoding: "utf-8",
          stdio: ["ignore", "pipe", "ignore"],
          timeout: 5_000,
        });
        const key = out.trim();
        if (key) return key;
      } catch {
        // Command failed (file missing, non-zero exit) — fall through to
        // auth.json so a manually saved key still works.
      }
    } else {
      return configKey;
    }
  }
  // Check auth.json (stored by /login)
  const authPath = join(getAgentDir(), "auth.json");
  try {
    if (existsSync(authPath)) {
      const auth = JSON.parse(readFileSync(authPath, "utf-8"));
      const entry = auth[providerName];
      if (entry?.type === "api_key" && entry?.key) {
        return entry.key;
      }
    }
  } catch {}
  // Check environment variable
  const envVar = `${providerName.toUpperCase().replace(/[^A-Z0-9]/g, "_")}_API_KEY`;
  if (typeof process !== "undefined" && process.env?.[envVar]) {
    return process.env[envVar];
  }
  return undefined;
}

async function discoverModels(
  baseUrl: string,
  apiKey?: string,
  retries = 2,
): Promise<any[]> {
  const url = `${baseUrl.replace(/\/+$/, "")}/models`;
  const headers: Record<string, string> = {};
  if (apiKey) {
    headers["Authorization"] = `Bearer ${apiKey}`;
  }
  for (let attempt = 1; attempt <= retries; attempt++) {
    try {
      const res = await fetch(url, {
        signal: AbortSignal.timeout(20_000),
        headers,
      });
      if (!res.ok) throw new Error(`GET ${url} returned ${res.status}`);
      const data = await res.json();
      return data.data ?? [];
    } catch (err) {
      if (attempt < retries && String(err).includes("terminated")) {
        console.log(
          `[discovery] models fetch attempt ${attempt}/${retries} was terminated, retrying...`,
        );
        await new Promise((r) => setTimeout(r, 1000));
        continue;
      }
      throw err;
    }
  }
  throw new Error("fetch failed after " + retries + " retries");
}

/** LiteLLM keeps context metadata in /model/info rather than /v1/models. */
async function discoverModelInfo(
  baseUrl: string,
  apiKey?: string,
): Promise<Map<string, any>> {
  const url = new URL(`${baseUrl.replace(/\/+$/, "")}/../model/info`);
  const headers: Record<string, string> = {};
  if (apiKey) {
    headers["Authorization"] = `Bearer ${apiKey}`;
  }
  const res = await fetch(url, {
    signal: AbortSignal.timeout(20_000),
    headers,
  });
  if (!res.ok) throw new Error(`GET ${url} returned ${res.status}`);
  const data = await res.json();
  return new Map(
    (data.data ?? []).map((entry: any) => [entry.model_name, entry]),
  );
}

/** Whether `baseUrl` is this machine, where a probe costs a local token. */
function isLoopbackUrl(baseUrl: string): boolean {
  try {
    const host = new URL(baseUrl).hostname.replace(/^\[|\]$/g, "");
    return (
      host === "localhost" ||
      host === "::1" ||
      /^127\.\d+\.\d+\.\d+$/.test(host)
    );
  } catch {
    return false;
  }
}

function effortCachePath(): string {
  return join(getAgentDir(), "thinking-levels.json");
}

function readEffortCache(): Record<string, ThinkingProbe> {
  try {
    const path = effortCachePath();
    if (!existsSync(path)) return {};
    const raw = JSON.parse(readFileSync(path, "utf-8"));
    return raw && typeof raw === "object" ? raw : {};
  } catch {
    return {};
  }
}

function writeEffortCache(cache: Record<string, ThinkingProbe>): void {
  try {
    writeFileSync(effortCachePath(), JSON.stringify(cache, null, 2) + "\n");
  } catch {
    // A read-only agent dir only costs us the cache, not the levels.
  }
}

/**
 * Asks one question of the server: does it accept this `reasoning_effort`?
 * 2xx is yes. A 4xx that names the effort is no. Everything else — timeout,
 * 5xx, a complaint about another field — is inconclusive, and the caller
 * keeps the levels it already had instead of guessing at the model's limits.
 */
async function probeEffort(
  baseUrl: string,
  apiKey: string | undefined,
  modelId: string,
  effort: string,
): Promise<"ok" | "rejected" | "unknown"> {
  const headers: Record<string, string> = {
    "content-type": "application/json",
  };
  if (apiKey) headers.Authorization = `Bearer ${apiKey}`;
  try {
    const res = await fetch(
      `${baseUrl.replace(/\/+$/, "")}/chat/completions`,
      {
        method: "POST",
        headers,
        body: JSON.stringify({
          model: modelId,
          messages: [{ role: "user", content: "x" }],
          max_tokens: 1,
          stream: false,
          reasoning_effort: effort,
        }),
        signal: AbortSignal.timeout(PROBE_TIMEOUT_MS),
      },
    );
    if (res.ok) return "ok";
    const text = (await res.text().catch(() => "")).slice(0, 500);
    const aboutEffort =
      /reasoning|thinking|effort/i.test(text) &&
      new RegExp(effort, "i").test(text);
    return res.status >= 400 && res.status < 500 && aboutEffort
      ? "rejected"
      : "unknown";
  } catch {
    return "unknown";
  }
}

/**
 * Levels `modelId` accepts, cached per baseUrl+model for a week. Returns null
 * when the server will not answer cleanly and no earlier probe is on disk.
 */
async function probeThinkingEfforts(
  baseUrl: string,
  apiKey: string | undefined,
  modelId: string,
): Promise<ThinkingProbe | null> {
  const key = `${baseUrl.replace(/\/+$/, "")}|${modelId}`;
  const cache = readEffortCache();
  const hit = cache[key];
  if (hit && Array.isArray(hit.efforts) && Date.now() - hit.checkedAt < EFFORT_CACHE_TTL_MS) {
    return hit;
  }

  const efforts: string[] = [];
  for (const effort of PROBE_THINKING_EFFORTS) {
    const verdict = await probeEffort(baseUrl, apiKey, modelId, effort);
    if (verdict === "unknown") return hit ?? null;
    if (verdict === "ok") efforts.push(effort);
  }
  if (efforts.length === 0) return hit ?? null;

  let off: string | null = null;
  for (const value of PROBE_OFF_EFFORTS) {
    if ((await probeEffort(baseUrl, apiKey, modelId, value)) === "ok") {
      off = value;
      break;
    }
  }

  const probe: ThinkingProbe = { efforts, off, checkedAt: Date.now() };
  cache[key] = probe;
  writeEffortCache(cache);
  return probe;
}

export default async function (pi: ExtensionAPI) {
  const modelsPath = join(getAgentDir(), "models.json");

  if (!existsSync(modelsPath)) {
    console.log("[discovery] No models.json found");
    return;
  }

  let config: any;
  try {
    config = JSON.parse(readFileSync(modelsPath, "utf-8"));
  } catch (err) {
    console.log(`[discovery] Failed to parse models.json: ${err}`);
    return;
  }

  const providers = config.providers ?? {};
  const entries = Object.entries(providers) as Array<[string, any]>;

  for (const [name, provider] of entries) {
    if (!provider.baseUrl || !provider.api) continue;
    if (provider.api !== "openai-completions") continue;

    const apiKey = resolveApiKey(name, provider.apiKey);

    // Step 1: try discovery with api key first if available
    let lastErr: unknown;
    let models: any[] = [];
    try {
      if (apiKey) {
        models = await discoverModels(provider.baseUrl, apiKey);
      } else {
        models = await discoverModels(provider.baseUrl);
      }
    } catch (err) {
      lastErr = err;
      if (
        apiKey &&
        (String(err).includes("401") || String(err).includes("402"))
      ) {
        console.log(
          `[discovery] ${name}: ${String(err).includes("402") ? "402" : "401"} (auth required), retrying with api key`,
        );
        try {
          models = await discoverModels(provider.baseUrl, apiKey);
          lastErr = undefined;
        } catch (err2) {
          lastErr = err2;
        }
      }
    }

    if (lastErr) {
      console.log(`[discovery] ${name}: failed — ${lastErr}`);
      try {
        pi.unregisterProvider(name);
      } catch {}
      pi.registerProvider(name, {
        baseUrl: provider.baseUrl,
        apiKey: apiKey ?? "placeholder",
        api: provider.api,
        models: [
          {
            id: `${name}/pending-discovery`,
            name: `${name} (login to discover models)`,
            reasoning: false,
            input: ["text"],
            cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
            contextWindow: 4096,
            maxTokens: 1024,
          },
        ],
      });
      continue;
    }

    if (models.length === 0) {
      console.log(
        `[discovery] ${name}: no models found at ${provider.baseUrl}`,
      );
      try {
        pi.unregisterProvider(name);
      } catch {}
      pi.registerProvider(name, {
        baseUrl: provider.baseUrl,
        apiKey: apiKey ?? "placeholder",
        api: provider.api,
        models: [
          {
            id: `${name}/pending-discovery`,
            name: `${name} (no models returned)`,
            reasoning: false,
            input: ["text"],
            cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
            contextWindow: 4096,
            maxTokens: 1024,
          },
        ],
      });
      continue;
    }

    let modelInfoByName = new Map<string, any>();
    try {
      modelInfoByName = await discoverModelInfo(provider.baseUrl, apiKey);
    } catch (err) {
      // Plain vLLM and other OpenAI-compatible servers do not expose this
      // LiteLLM endpoint; their /v1/models metadata remains sufficient.
      console.log(`[discovery] ${name}: no /model/info metadata — ${err}`);
    }

    const capByName = (m: any) => m["metadata"]?.["capabilities"] ?? {};
    const pricing = (m: any) => m["metadata"]?.["pricing"] ?? {};
    const modelInfo = (m: any) => modelInfoByName.get(m.id)?.model_info ?? {};
    const ctx = (m: any) => {
      const info = modelInfo(m);
      return (
        m["context_length"] ??
        m["max_model_len"] ??
        m["max_context_window"] ??
        m["metadata"]?.["limits"]?.["max_context_length"] ??
        m["meta"]?.["n_ctx"] ??
        m["meta"]?.["n_ctx_train"] ??
        info.max_input_tokens ??
        info.max_tokens ??
        128000
      );
    };
    const input = (m: any) =>
      capByName(m)["vision"] ? ["text", "image"] : ["text"];
    const providerReasoning = provider.reasoning === true;

    // Levels to keep when neither config, litellm metadata, nor a probe says
    // anything. A guess, and only for servers that advertise no table at all.
    const CONSERVATIVE_MAP = {
      off: null,
      minimal: "low",
      low: "low",
      medium: "medium",
      high: "high",
    };

    // Litellm /model/info carries per-level reasoning-effort flags (explicit
    // false = unsupported; null = litellm "unset" = default-supported). Without
    // this, litellm providers whose metadata knows the model reasons (e.g.
    // chatgpt/codex) never get reasoning_effort from clients and silently run
    // at the backend default.
    const litellmThinkingMap = (m: any) => {
      const info = modelInfo(m);
      const map: Record<string, string | null> = {
        off: info.supports_none_reasoning_effort === false ? null : "none",
        minimal:
          info.supports_minimal_reasoning_effort === false ? null : "minimal",
        low: info.supports_low_reasoning_effort === false ? null : "low",
        medium: "medium",
        high: "high",
      };
      if (info.supports_xhigh_reasoning_effort === true) map["xhigh"] = "xhigh";
      if (info.supports_max_reasoning_effort === true) map["max"] = "max";
      return map;
    };

    /** Whether /model/info states reasoning support for `m` rather than omitting it. */
    const knownLiteLLM = (m: any) =>
      [
        "supports_reasoning",
        "supports_none_reasoning_effort",
        "supports_low_reasoning_effort",
        "supports_xhigh_reasoning_effort",
        "supports_max_reasoning_effort",
      ].some((key) => typeof modelInfo(m)[key] === "boolean");

    /** Levels pinned in models.json, as pi's map verbatim or as level names. */
    const pinnedThinkingMap = (): Record<string, string | null> | undefined => {
      if (provider.thinkingLevelMap && typeof provider.thinkingLevelMap === "object") {
        return provider.thinkingLevelMap;
      }
      if (!Array.isArray(provider.thinkingLevels)) return undefined;
      const wanted: string[] = provider.thinkingLevels.filter((level: string) =>
        (PI_THINKING_LEVELS as readonly string[]).includes(level),
      );
      const map: Record<string, string | null> = {};
      for (const level of PI_THINKING_LEVELS) {
        if (!wanted.includes(level)) {
          map[level] = null;
        } else {
          map[level] =
            level === "off" ? (provider.thinkingOffValue ?? "none") : level;
        }
      }
      return map;
    };

    /**
     * Which thinking levels to offer `m`, and what to send for each. Levels a
     * server rejects are mapped to null so pi hides them and clamps a saved
     * request to a level that exists, instead of 400ing mid-session.
     */
    const resolveThinkingMap = async (
      m: any,
      isReasoning: boolean,
    ): Promise<Record<string, string | null> | undefined> => {
      if (!isReasoning) return undefined;
      const pinned = pinnedThinkingMap();
      if (pinned) return pinned;
      if (knownLiteLLM(m)) return litellmThinkingMap(m);

      const probeOn =
        provider.probeThinkingLevels === true ||
        (provider.probeThinkingLevels !== false &&
          isLoopbackUrl(provider.baseUrl));
      if (!probeOn) return CONSERVATIVE_MAP;

      const probed = await probeThinkingEfforts(provider.baseUrl, apiKey, m.id);
      if (!probed) return CONSERVATIVE_MAP;
      const map: Record<string, string | null> = {
        off: probed.off,
        // `minimal` is not offered from a probe: servers that take the word
        // usually treat it as no thinking at all, which is `off`, not a level.
        minimal: null,
        low: null,
        medium: null,
        high: null,
        xhigh: null,
        max: null,
      };
      for (const effort of probed.efforts) {
        if ((PI_THINKING_LEVELS as readonly string[]).includes(effort)) {
          map[effort] = effort;
        }
      }
      console.log(
        `[discovery] ${name}: ${m.id} thinking ${probed.efforts.join("|") || "off only"}` +
          (probed.off ? ` (off=${probed.off})` : ""),
      );
      return map;
    };

    const buildModelDef = async (m: any, suffix = "", flex = false) => {
      const caps = capByName(m);
      const p = pricing(m);
      const meta = m["metadata"] ?? {};
      const backendModel = modelInfoByName
        .get(m.id)
        ?.litellm_params?.model?.replace(/^[^/]+\//, "");
      const isReasoning =
        caps["reasoning"] || caps["reasoning_effort"] || providerReasoning ||
        modelInfo(m).supports_reasoning === true;
      return {
        id: m.id + suffix,
        name:
          (meta["display_name"] ?? backendModel ?? m.id) +
          (suffix ? " (flex)" : ""),
        reasoning: isReasoning,
        thinkingLevelMap: await resolveThinkingMap(m, isReasoning),
        input: input(m),
        cost: {
          input:
            ((p["input_per_million"] ?? 0) * (flex ? 0.65 : 1)) / 1_000_000,
          output:
            ((p["output_per_million"] ?? 0) * (flex ? 0.65 : 1)) / 1_000_000,
          cacheRead:
            ((p["cached_input_per_million"] ?? 0) * (flex ? 0.65 : 1)) /
            1_000_000,
          cacheWrite: 0,
        },
        contextWindow: ctx(m),
        maxTokens: 16384,
        compat: {
          supportsDeveloperRole: false,
        },
      };
    };

    // Built one at a time: an effort probe is a real generation on a local
    // server, and parallel models would compete for the same few slots.
    const allModels: any[] = [];
    for (const m of models) allModels.push(await buildModelDef(m));
    if (FLEX_PROVIDERS.has(name)) {
      for (const m of models) allModels.push(await buildModelDef(m, "-flex", true));
    }

    // If maxConcurrency is set, register with the shared FIFO proxy
    let effectiveBaseUrl = provider.baseUrl;
    const maxConcurrency = provider.maxConcurrency;
    if (typeof maxConcurrency === "number" && maxConcurrency > 0) {
      const proxyBase = "http://127.0.0.1:3080";
      const origUrl = new URL(provider.baseUrl);
      effectiveBaseUrl = proxyBase + "/" + name + origUrl.pathname;
      try {
        await fetch(proxyBase + "/__register", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            id: name,
            target: provider.baseUrl,
            concurrency: maxConcurrency,
          }),
          signal: AbortSignal.timeout(5_000),
        });
        console.log(
          `[discovery] ${name}: registered with queue proxy (concurrency=${maxConcurrency})`,
        );
      } catch (err) {
        console.log(
          `[discovery] ${name}: queue proxy registration failed — ${err}`,
        );
      }
    }

    try {
      pi.unregisterProvider(name);
    } catch {}
    pi.registerProvider(name, {
      baseUrl: effectiveBaseUrl,
      apiKey: apiKey ?? "placeholder",
      api: provider.api,
      models: allModels,
    });

    console.log(
      `[discovery] ${name}: registered ${allModels.length} models` +
        (effectiveBaseUrl !== provider.baseUrl ? ` via queue proxy` : ""),
    );
    // Debug: log the baseUrl being used
    if (allModels.length > 0) {
      console.log(`[discovery] ${name}: baseUrl = ${effectiveBaseUrl}`);
    }
  }
}
