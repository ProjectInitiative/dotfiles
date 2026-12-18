/**
 * Activity Summary Extension — Antigravity-style one-line activity
 *
 * Two things:
 *   1. Collapses verbose thinking blocks into a single summary line (display
 *      only — the full thinking stays in the session and model context).
 *   2. Replaces the "thinking…" working loader with a live one-line
 *      description of what the agent is doing right now: the latest thought
 *      snippet, the tool being executed, or "responding".
 *
 * Commands:
 *   /think   Toggle collapsed (one-line) vs full thinking blocks
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { truncateToWidth, visibleWidth } from "@earendil-works/pi-tui";

const THINK_PREFIX = "💭 ";
const WORKING_THROTTLE_MS = 120;
const SUMMARY_MAX = 120;
const WORKING_SNIPPET_MAX = 90;

let thinkingExpanded = false;

function cleanThinking(text: string): string {
  return text
    .replace(/```[\s\S]*?```/g, " ")
    .replace(/`/g, "")
    .replace(/\*\*/g, "")
    .replace(/^#{1,6}\s+/gm, "")
    .replace(/\s+/g, " ")
    .trim();
}

function firstSentence(text: string): string {
  const m = text.match(/^(.{1,120}?[.!?])(?:\s|$)/);
  return m ? m[1] : text.slice(0, SUMMARY_MAX);
}

function summarizeThinking(markdown: string, width: number): string {
  const cleaned = cleanThinking(markdown);
  if (!cleaned) return "";
  const avail = Math.max(8, width - visibleWidth(THINK_PREFIX));
  // Always anchor on the opening sentence. The previous "streaming tail"
  // scrolled left on every token (marquee) because the newest reasoning was
  // re-rendered each delta; the opening sentence is stable once the first
  // clause arrives, so the line sits still while the model thinks.
  return THINK_PREFIX + truncateToWidth(firstSentence(cleaned), avail, "…");
}

function shortToolName(name: string): string {
  if (name.startsWith("mcp__")) {
    const parts = name.split("__");
    if (parts.length >= 3) {
      return `${parts[1]}/${parts.slice(2).join("__")}`;
    }
  }
  return name;
}

function summarizeToolArgs(args: unknown): string {
  if (!args || typeof args !== "object") return "";
  const a = args as Record<string, unknown>;
  const key = ["command", "path", "url", "query", "pattern", "title"].find(
    (k) => typeof a[k] === "string" && (a[k] as string).trim().length > 0,
  );
  let raw: string;
  if (key) raw = String(a[key]);
  else if (Array.isArray(a.queries)) raw = a.queries.map(String).join(", ");
  else if (typeof a.code === "string") raw = a.code;
  else raw = JSON.stringify(a);
  return raw.replace(/\s+/g, " ").trim().slice(0, 80);
}

export default function (pi: ExtensionAPI) {
  let thinkBuf = "";
  let thinkStartedAt = 0;
  let lastWorkingUpdate = 0;

  function setWorking(ctx: any, text: string, force = false) {
    if (!ctx?.hasUI) return;
    const now = Date.now();
    if (!force && now - lastWorkingUpdate < WORKING_THROTTLE_MS) return;
    lastWorkingUpdate = now;
    ctx.ui.setWorkingMessage(text);
  }

  function resetWorking(ctx: any) {
    if (!ctx?.hasUI) return;
    lastWorkingUpdate = 0;
    ctx.ui.setWorkingMessage();
  }

  // ── Collapse thinking blocks to one line ──────────────────────────────────
  pi.registerMarkdownTransformer(
    (markdown, { messageType, availableWidth }) => {
      if (messageType !== "assistant-thinking") return markdown;
      if (thinkingExpanded) return markdown;
      return summarizeThinking(markdown, availableWidth) || markdown;
    },
    { messageTypes: ["assistant-thinking"] },
  );

  // ── Live one-line activity in the working loader ──────────────────────────
  pi.on("agent_start", async (_event, ctx) => {
    thinkBuf = "";
    thinkStartedAt = 0;
    setWorking(ctx, "💭 thinking…", true);
  });

  pi.on("turn_start", async (_event, ctx) => {
    thinkBuf = "";
    thinkStartedAt = 0;
    setWorking(ctx, "💭 thinking…", true);
  });

  pi.on("message_update", async (event, ctx) => {
    const ev = (event as any).assistantMessageEvent;
    if (!ev) return;

    if (ev.type === "thinking_start") {
      thinkBuf = "";
      thinkStartedAt = Date.now();
      setWorking(ctx, "💭 thinking…", true);
      return;
    }
    if (ev.type === "thinking_delta") {
      thinkBuf += ev.delta ?? "";
      const cleaned = cleanThinking(thinkBuf);
      if (cleaned) {
        // Stable opening clause (no tail marquee) + a word counter so the
        // loader still shows progress while the sentence itself sits still.
        const words = cleaned.split(/\s+/).length;
        setWorking(
          ctx,
          THINK_PREFIX + firstSentence(cleaned).slice(0, WORKING_SNIPPET_MAX) +
            ` (${words}w)`,
        );
      }
      return;
    }
    if (ev.type === "thinking_end") {
      const cleaned = cleanThinking(thinkBuf || ev.content || "");
      const summary = firstSentence(cleaned);
      const secs = thinkStartedAt
        ? ((Date.now() - thinkStartedAt) / 1000).toFixed(1)
        : "";
      const label = secs ? `💭 thought for ${secs}s` : "💭 thought";
      setWorking(
        ctx,
        summary ? `${label} (${summary.slice(0, 60)}…)` : label,
        true,
      );
      return;
    }
    if (ev.type === "text_delta") {
      setWorking(ctx, "✍ responding…");
      return;
    }
    if (ev.type === "toolcall_start" || ev.type === "toolcall_delta") {
      setWorking(ctx, "⚙ preparing tool…");
      return;
    }
  });

  pi.on("tool_execution_start", async (event, ctx) => {
    const args = summarizeToolArgs((event as any).args);
    const name = shortToolName((event as any).toolName ?? "tool");
    setWorking(ctx, `⚙ ${name}${args ? ` ${args}` : ""}`, true);
  });

  pi.on("tool_execution_end", async (_event, ctx) => {
    setWorking(ctx, "💭 thinking…", true);
  });

  pi.on("agent_end", async (_event, ctx) => {
    resetWorking(ctx);
  });

  // ── /think — toggle collapsed vs full thinking ────────────────────────────
  pi.registerCommand("think", {
    description: "Toggle collapsed (one-line) vs full thinking blocks",
    handler: async (_args, ctx) => {
      thinkingExpanded = !thinkingExpanded;
      // Force existing assistant message components to re-run the markdown
      // transformer: setHiddenThinkingLabel re-renders every assistant row.
      ctx.ui.setHiddenThinkingLabel();
      ctx.ui.notify(
        thinkingExpanded
          ? "Thinking blocks: full"
          : "Thinking blocks: one-line summary",
        "info",
      );
    },
  });
}
