/**
 * Remote Provider Discovery Extension
 *
 * Auto-discovers models from remote OpenAI-compatible providers at startup.
 * Reads provider configs from ~/.pi/agent/models.json — any provider with
 * a baseUrl/api set but no models list gets models discovered dynamically
 * via GET /v1/models.
 *
 * API keys are handled via pi's /login — no need to store them in config.
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { join } from "node:path";
import { getAgentDir } from "@earendil-works/pi-coding-agent";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { execSync } from "node:child_process";
import { URL } from "node:url";
/** Providers that support -flex variants (NeuralWatt) */
const FLEX_PROVIDERS = new Set(["neuralwatt"]);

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

    // Litellm /model/info carries per-level reasoning-effort flags
    // (explicit false = unsupported; null = litellm "unset" = default-supported).
    // Models discovered via plain OpenAI-compatible servers have no such info
    // and keep the conservative default map. Without this, litellm providers
    // whose metadata knows the model reasons (e.g. chatgpt/codex) never get
    // reasoning_effort from clients and silently run at the backend default.
    const buildThinkingLevelMap = (m: any, isReasoning: boolean) => {
      if (!isReasoning) return undefined;
      const info = modelInfo(m);
      if (info.supports_reasoning !== true) {
        return {
          off: null,
          minimal: "low",
          low: "low",
          medium: "medium",
          high: "high",
        };
      }
      const map: Record<string, string | null> = {
        off: info.supports_none_reasoning_effort === false ? null : "none",
        minimal: info.supports_minimal_reasoning_effort === false ? null : "minimal",
        low: info.supports_low_reasoning_effort === false ? null : "low",
        medium: "medium",
        high: "high",
      };
      if (info.supports_xhigh_reasoning_effort === true) map["xhigh"] = "xhigh";
      if (info.supports_max_reasoning_effort === true) map["max"] = "max";
      return map;
    };

    const buildModelDef = (m: any, suffix = "", flex = false) => {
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
        thinkingLevelMap: buildThinkingLevelMap(m, isReasoning),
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

    const allModels = [
      ...models.map((m: any) => buildModelDef(m)),
      ...(FLEX_PROVIDERS.has(name)
        ? models.map((m: any) => buildModelDef(m, "-flex", true))
        : []),
    ];

    // Fold LiteLLM wildcard model-discovery results into their stable alias.
    // A wildcard deployment (model_name "<alias>/*") makes LiteLLM list the
    // live upstream id as "<alias>/<live-id>" (e.g.
    // dgx-spark/DeepSeek-V4.1-Flash-1214). Adopt that live id as the alias's
    // display name and drop the discovery-only duplicate, so a stable model
    // id/default tracks the live resident with zero config merges.
    const liveByAlias = new Map<string, string>();
    for (const m of allModels) {
      const slash = m.id.indexOf("/");
      if (slash <= 0) continue;
      const alias = m.id.slice(0, slash);
      const live = m.id.slice(slash + 1);
      if (live && !liveByAlias.has(alias)) liveByAlias.set(alias, live);
    }
    if (liveByAlias.size > 0) {
      const staticIds = new Set(allModels.map((m) => m.id));
      for (const m of allModels) {
        const live = liveByAlias.get(m.id);
        if (live) m.name = live;
      }
      for (let i = allModels.length - 1; i >= 0; i--) {
        const id = allModels[i].id;
        const slash = id.indexOf("/");
        if (slash > 0 && staticIds.has(id.slice(0, slash))) {
          allModels.splice(i, 1);
        }
      }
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
