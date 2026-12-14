/**
 * Lightweight Workflow UX Extension for pi-coding-agent
 *
 * Adds Claude Code / Antigravity-style workflow primitives with zero npm deps:
 *   - `todo` tool + live checklist widget above the editor
 *   - `ask_user` tool for structured multiple-choice / freeform prompts
 *   - `/plan` command (and `Ctrl+Alt+P`) for read-only planning mode
 */

import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import { Text } from "@earendil-works/pi-tui";
import { Type } from "typebox";

type TodoStatus = "pending" | "in_progress" | "done" | "failed" | "skipped";

interface TodoItem {
  title: string;
  status: TodoStatus;
}

const MUTATING_BASH_RE =
  /\b(rm|mv|cp|mkdir|rmdir|touch|chmod|chown|chgrp|ln|install|tee|truncate|dd|mkfs|git\s+(commit|push|reset|checkout|switch|merge|rebase|cherry-pick|apply|am|clean|rm|mv)|npm\s+install|yarn\s+add|pnpm\s+(add|install)|nixos-rebuild|home-manager)\b|(?<![<>])>{1,2}(?![&>])/;

const STATUS_ICON: Record<TodoStatus, string> = {
  pending: "○",
  in_progress: "▸",
  done: "✓",
  failed: "✗",
  skipped: "–",
};

export default function (pi: ExtensionAPI) {
  let todos: TodoItem[] = [];
  let planMode = false;
  let latestCtx: ExtensionContext | null = null;

  function renderTodoWidget(ctx: ExtensionContext | null) {
    if (!ctx?.hasUI) return;
    if (todos.length === 0) {
      ctx.ui.setWidget("todo", undefined);
      return;
    }
    const snapshot = todos.map((t) => ({ ...t }));
    const doneCount = snapshot.filter((t) => t.status === "done" || t.status === "skipped").length;

    ctx.ui.setWidget("todo", (_tui, theme) => {
      const lines = [theme.fg("muted", theme.bold(`Tasks (${doneCount}/${snapshot.length})`))];
      for (const item of snapshot) {
        const icon = STATUS_ICON[item.status];
        let styledLine: string;
        if (item.status === "done") {
          styledLine = `  ${theme.fg("success", icon)} ${theme.fg("dim", item.title)}`;
        } else if (item.status === "in_progress") {
          styledLine = `  ${theme.fg("accent", theme.bold(`${icon} ${item.title}`))}`;
        } else if (item.status === "failed") {
          styledLine = `  ${theme.fg("error", `${icon} ${item.title}`)}`;
        } else {
          styledLine = `  ${theme.fg("dim", `${icon} ${item.title}`)}`;
        }
        lines.push(styledLine);
      }
      return new Text(lines.join("\n"), 0, 0);
    });
  }

  function updatePlanStatus(ctx: ExtensionContext | null) {
    if (!ctx?.hasUI) return;
    ctx.ui.setStatus("plan", planMode ? "⏸ plan mode" : undefined);
  }

  function togglePlanMode(ctx: ExtensionContext, next?: boolean) {
    planMode = next ?? !planMode;
    updatePlanStatus(ctx);
    ctx.ui.notify(
      planMode
        ? "Plan mode ON — write/edit/mutating bash blocked until /plan off"
        : "Plan mode OFF — normal execution resumed",
      "info",
    );
  }

  pi.on("session_start", (_event, ctx) => {
    latestCtx = ctx;
    renderTodoWidget(ctx);
    updatePlanStatus(ctx);
  });

  // ── Plan Mode Guard & Prompt Hint ────────────────────────────────────────

  pi.on("tool_call", (event) => {
    if (!planMode) return;
    if (event.toolName === "write" || event.toolName === "edit") {
      return {
        block: true,
        reason: `Plan mode is active — "${event.toolName}" is blocked. Present your plan or ask the user to run /plan to exit.`,
      };
    }
    if (event.toolName === "bash") {
      const cmd = String((event.input as { command?: string }).command ?? "");
      if (MUTATING_BASH_RE.test(cmd)) {
        return {
          block: true,
          reason: `Plan mode is active — mutating bash command blocked. Use read-only inspection or ask the user to run /plan to exit.`,
        };
      }
    }
  });

  pi.on("before_agent_start", (event) => {
    if (!planMode) return;
    return {
      systemPrompt: `${event.systemPrompt}\n\n[PLAN MODE ACTIVE] Explore the codebase read-only and propose a clear plan. Do not attempt to edit files until the user exits plan mode (/plan).`,
    };
  });

  pi.registerCommand("plan", {
    description: "Toggle read-only planning mode: /plan [on | off]",
    handler: async (args, ctx) => {
      latestCtx = ctx;
      const arg = args.trim().toLowerCase();
      if (arg === "on") togglePlanMode(ctx, true);
      else if (arg === "off") togglePlanMode(ctx, false);
      else togglePlanMode(ctx);
    },
  });

  pi.registerShortcut("ctrl+alt+p", {
    description: "Toggle plan mode",
    handler: async (ctx) => {
      latestCtx = ctx;
      togglePlanMode(ctx);
    },
  });

  pi.registerCommand("todo", {
    description: "Manage checklist widget: /todo [clear]",
    handler: async (args, ctx) => {
      latestCtx = ctx;
      if (args.trim() === "clear") {
        todos = [];
        renderTodoWidget(ctx);
        ctx.ui.notify("Cleared todo checklist.", "info");
        return;
      }
      if (todos.length === 0) {
        ctx.ui.notify("No active todo items.", "info");
        return;
      }
      const summary = todos.map((t) => `${STATUS_ICON[t.status]} ${t.title}`).join("\n");
      ctx.ui.notify(summary, "info");
    },
  });

  // ── Tool: todo ───────────────────────────────────────────────────────────

  pi.registerTool({
    name: "todo",
    label: "todo",
    description:
      "Update the live step checklist shown to the user for multi-step tasks (3-10 concise steps). Always pass the full ordered list.",
    parameters: Type.Object({
      items: Type.Array(
        Type.Object({
          title: Type.String({ description: "Short imperative step title (2-7 words)" }),
          status: Type.Union([
            Type.Literal("pending"),
            Type.Literal("in_progress"),
            Type.Literal("done"),
            Type.Literal("failed"),
            Type.Literal("skipped"),
          ]),
        }),
      ),
    }),
    renderShell: "self",

    async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
      latestCtx = ctx;
      todos = params.items;
      renderTodoWidget(ctx);
      const done = todos.filter((t) => t.status === "done").length;
      return {
        content: [{ type: "text", text: `Checklist updated (${done}/${todos.length} done).` }],
        details: { total: todos.length, done },
      };
    },

    renderCall(args, theme) {
      const count = Array.isArray(args.items) ? args.items.length : 0;
      return new Text(theme.fg("accent", `todo (${count} steps)`), 0, 0);
    },
  });

  // ── Tool: ask_user ───────────────────────────────────────────────────────

  pi.registerTool({
    name: "ask_user",
    label: "ask_user",
    description:
      "Ask the user a clarifying question with optional multiple-choice options. Use when requirements or design choices are ambiguous.",
    parameters: Type.Object({
      question: Type.String({ description: "Clear question for the user" }),
      options: Type.Optional(
        Type.Array(Type.String(), {
          description: "Optional list of choices; if omitted, prompts for freeform text input.",
        }),
      ),
    }),
    renderShell: "self",

    async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
      latestCtx = ctx;
      if (!ctx.hasUI) {
        return {
          content: [{ type: "text", text: "UI not available to prompt user." }],
          details: { error: true },
          isError: true,
        };
      }

      if (params.options && params.options.length > 0) {
        const choice = await ctx.ui.select(params.question, params.options);
        if (choice === undefined) {
          return {
            content: [{ type: "text", text: "User cancelled selection." }],
            details: { cancelled: true },
          };
        }
        return {
          content: [{ type: "text", text: `User selected: ${choice}` }],
          details: { answer: choice },
        };
      }

      const answer = await ctx.ui.input(params.question);
      if (answer === undefined) {
        return {
          content: [{ type: "text", text: "User cancelled input." }],
          details: { cancelled: true },
        };
      }
      return {
        content: [{ type: "text", text: `User answered: ${answer}` }],
        details: { answer },
      };
    },

    renderCall(args, theme) {
      return new Text(theme.fg("accent", `ask_user: ${args.question}`), 0, 0);
    },
  });
}
