/**
 * Background Tasks & Non-Blocking Bash Extension for pi-coding-agent
 *
 * Solves the blocking-turn problem where a stuck or long-running `bash`
 * command freezes the agent loop and prevents steering/follow-ups.
 *
 * Features:
 *   - Overrides `bash` with:
 *       * `background: true` to spawn immediately in the background
 *       * `wait_seconds` (default 30s, 0 = disable) to auto-promote slow/stuck
 *         commands into background tasks instead of blocking indefinitely
 *       * `Ctrl+Shift+B` (or `/bg`) to detach a currently running foreground
 *         command into a background task on demand without killing it
 *   - Companion task management tools:
 *       * `task_status` — list tasks or read status & output (tail or incremental)
 *       * `task_wait`   — wait up to N seconds (max 30s) for a task to finish
 *       * `task_kill`   — terminate a running task (or all tasks)
 *       * `task_input`  — send stdin to a running task
 *   - Reactive completion notifications: wakes up an idle agent (or queues a
 *     follow-up when streaming) when a background task finishes.
 *   - Live footer status + `/tasks` command for manual inspection & cleanup.
 */

import { spawn, type ChildProcess } from "node:child_process";
import { createWriteStream, mkdirSync, readFileSync, statSync, type WriteStream } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  DEFAULT_MAX_BYTES,
  DEFAULT_MAX_LINES,
  formatSize,
  truncateTail,
  type BashToolDetails,
  type ExtensionAPI,
  type ExtensionContext,
  type Theme,
} from "@earendil-works/pi-coding-agent";
import {
  replaceControlCharacters,
  stripTerminalSequences,
  Text,
  truncateToWidth,
  visibleWidth,
} from "@earendil-works/pi-tui";
import { Type } from "typebox";

// ─── Types & State ───────────────────────────────────────────────────────────

type TaskStatus = "running" | "exited" | "killed";

interface BackgroundTask {
  id: string;
  command: string;
  cwd: string;
  pid: number | undefined;
  status: TaskStatus;
  exitCode: number | null;
  signal: string | null;
  startedAt: number;
  finishedAt: number | null;
  logPath: string;
  logStream: WriteStream;
  /** Rolling in-memory tail buffer (capped at MAX_MEM_BUFFER_BYTES) for fast UI/status reads. */
  memBuffer: string;
  /** Byte offset in logPath already returned by incremental task_status calls. */
  readOffset: number;
  child: ChildProcess;
  /** True once promoted to background (explicit, timeout, or Ctrl+Shift+B). */
  isBackground: boolean;
  /** True if we already sent a completion notification or user killed it. */
  notified: boolean;
  /** Resolves the foreground bash execute() early when promoted to background. */
  detachForeground?: (reason: string) => void;
  /** Waiters registered via task_wait. */
  exitWaiters: Array<() => void>;
}

const MAX_MEM_BUFFER_BYTES = 256 * 1024;
const DEFAULT_AUTO_BG_SECONDS = 30;
const MAX_WAIT_TOOL_SECONDS = 30;
const UPDATE_THROTTLE_MS = 150;

// Ephemeral /tasks panel: compact, colored, and auto-dismissing instead of
// dumping a permanent block into the chat history via ctx.ui.notify().
const TASK_PANEL_KEY = "tasks-panel";
const TASK_PANEL_LIST_TTL_MS = 15_000;
const TASK_PANEL_LOG_TTL_MS = 30_000;
const TASK_PANEL_MAX_TASKS = 6;
const TASK_PANEL_MAX_LOG_LINES = 12;
const TASK_PANEL_MAX_LINE_CHARS = 4096;

export default function (pi: ExtensionAPI) {
  let taskCounter = 0;
  let autoBgSeconds = DEFAULT_AUTO_BG_SECONDS;
  let notifyOnComplete = true;
  let grindEnabled = true;
  let grindCount = 0;
  const MAX_GRIND_RETRIES = 6;
  let lastTurnHadToolError = false;
  let latestCtx: ExtensionContext | null = null;
  let shuttingDown = false;
  let taskPanelTimer: ReturnType<typeof setTimeout> | null = null;
  let taskPanelVisible = false;

  const tasks = new Map<string, BackgroundTask>();
  const activeForegroundIds = new Set<string>();

  const sessionLogDir = join(tmpdir(), `pi-tasks-${process.pid}`);

  function ensureLogDir() {
    mkdirSync(sessionLogDir, { recursive: true });
  }

  function formatDuration(ms: number): string {
    const secs = ms / 1000;
    if (secs < 60) return `${secs.toFixed(1)}s`;
    const mins = Math.floor(secs / 60);
    const rem = Math.round(secs % 60);
    return `${mins}m${rem}s`;
  }

  function appendMemBuffer(task: BackgroundTask, chunk: string) {
    task.memBuffer += chunk;
    if (Buffer.byteLength(task.memBuffer, "utf-8") > MAX_MEM_BUFFER_BYTES) {
      // Keep the tail half when exceeding cap to avoid frequent slicing
      const buf = Buffer.from(task.memBuffer, "utf-8");
      task.memBuffer = buf.subarray(buf.length - MAX_MEM_BUFFER_BYTES / 2).toString("utf-8");
    }
  }

  function truncateOutputText(raw: string): {
    text: string;
    truncated: boolean;
    truncation?: ReturnType<typeof truncateTail>;
  } {
    if (!raw) return { text: "(no output)", truncated: false };
    const result = truncateTail(raw, {
      maxBytes: DEFAULT_MAX_BYTES,
      maxLines: DEFAULT_MAX_LINES,
    });
    if (!result.truncated) {
      return { text: result.content || "(no output)", truncated: false };
    }
    const startLine = result.totalLines - result.outputLines + 1;
    const endLine = result.totalLines;
    const note =
      result.truncatedBy === "lines"
        ? `[Showing lines ${startLine}-${endLine} of ${result.totalLines}]`
        : `[Showing lines ${startLine}-${endLine} of ${result.totalLines} (${formatSize(DEFAULT_MAX_BYTES)} limit)]`;
    return {
      text: `${result.content}\n\n${note}`,
      truncated: true,
      truncation: result,
    };
  }

  function killProcessGroup(task: BackgroundTask, sig: NodeJS.Signals = "SIGTERM") {
    if (task.status !== "running") return;
    const pid = task.pid;
    if (!pid) return;
    try {
      // Negative PID targets the entire detached process group
      process.kill(-pid, sig);
    } catch {
      try {
        task.child.kill(sig);
      } catch {
        // Process already exited
      }
    }
  }

  function updateStatusBar(ctx: ExtensionContext | null) {
    if (!ctx?.hasUI) return;
    const runningBg = Array.from(tasks.values()).filter(
      (t) => t.isBackground && t.status === "running",
    );
    if (runningBg.length === 0) {
      ctx.ui.setStatus("tasks", undefined);
      ctx.ui.setWidget("tasks", undefined);
      return;
    }
    const label =
      runningBg.length === 1
        ? `⚙ bg: ${runningBg[0].id} (${formatDuration(Date.now() - runningBg[0].startedAt)})`
        : `⚙ bg: ${runningBg.length} tasks`;
    ctx.ui.setStatus("tasks", label);

    const snapshot = runningBg.slice(0, 4).map((t) => ({
      id: t.id,
      elapsed: formatDuration(Date.now() - t.startedAt),
      cmd: t.command.replace(/\s+/g, " ").slice(0, 60) + (t.command.length > 60 ? "…" : ""),
    }));
    const extra = runningBg.length > 4 ? runningBg.length - 4 : 0;

    ctx.ui.setWidget("tasks", (_tui, theme) => {
      const rendered = snapshot.map(
        (t) =>
          `${theme.fg("warning", "⚙")} ${theme.fg("accent", t.id)} ${theme.fg("muted", `[${t.elapsed}]`)} ${theme.fg("dim", `$ ${t.cmd}`)}`,
      );
      if (extra > 0) {
        rendered.push(theme.fg("dim", `  … and ${extra} more (/tasks to list)`));
      }
      return new Text(rendered.join("\n"), 0, 0);
    });
  }

  function getTaskList(): BackgroundTask[] {
    return Array.from(tasks.values()).filter((t) => t.isBackground || t.status === "running");
  }

  function taskStatusParts(task: BackgroundTask, theme: Theme): { icon: string; label: string } {
    if (task.status === "running") {
      return { icon: theme.fg("warning", "●"), label: theme.fg("warning", "running") };
    }
    if (task.status === "killed") {
      const sig = task.signal ? ` ${task.signal}` : "";
      return { icon: theme.fg("error", "■"), label: theme.fg("error", `killed${sig}`) };
    }
    const code = task.exitCode ?? 0;
    if (code === 0) {
      return { icon: theme.fg("success", "✓"), label: theme.fg("success", "done") };
    }
    return { icon: theme.fg("error", "✗"), label: theme.fg("error", `exit ${code}`) };
  }

  function formatTaskPanelLine(task: BackgroundTask, theme: Theme, width: number): string {
    const { icon, label } = taskStatusParts(task, theme);
    const elapsed = formatDuration((task.finishedAt ?? Date.now()) - task.startedAt);
    const id = theme.fg("accent", task.id.padEnd(8));
    const status = label + " ".repeat(Math.max(1, 10 - visibleWidth(label)));
    const elapsedText = theme.fg("muted", elapsed.padStart(7));
    const prefix = `  ${icon} ${id} ${status} ${elapsedText} `;
    const command = task.command.replace(/\s+/g, " ").trim();
    const commandWidth = Math.max(8, width - visibleWidth(prefix) - 1);
    const color = task.status === "running" ? "text" : "dim";
    return prefix + theme.fg(color, truncateToWidth(command, commandWidth, "…"));
  }

  function buildTaskListLines(theme: Theme, width: number, ttlMs: number): string[] {
    const list = getTaskList();
    const running = list.filter((t) => t.status === "running").length;
    const finished = list.length - running;
    const title = theme.fg("accent", theme.bold("Background tasks"));
    const summary = theme.fg("muted", `${running} running · ${finished} finished`);
    const hint = theme.fg("dim", `auto-closes in ${Math.round(ttlMs / 1000)}s · /tasks hide`);
    const lines = [`${title} ${theme.fg("dim", "·")} ${summary} ${theme.fg("dim", "·")} ${hint}`];

    if (list.length === 0) {
      lines.push(theme.fg("dim", "  No background tasks."));
      return lines;
    }

    for (const task of list.slice(0, TASK_PANEL_MAX_TASKS)) {
      lines.push(formatTaskPanelLine(task, theme, width));
    }
    if (list.length > TASK_PANEL_MAX_TASKS) {
      lines.push(theme.fg("dim", `  … and ${list.length - TASK_PANEL_MAX_TASKS} more`));
    }
    return lines;
  }

  function buildTaskLogLines(task: BackgroundTask, theme: Theme, ttlMs: number): string[] {
    const { label } = taskStatusParts(task, theme);
    const elapsed = formatDuration((task.finishedAt ?? Date.now()) - task.startedAt);
    const command = task.command.replace(/\s+/g, " ").trim();
    const header = `${theme.fg("accent", theme.bold(task.id))} ${label} ${theme.fg("muted", elapsed)} ${theme.fg("dim", "·")} ${theme.fg("dim", command)}`;

    const cleaned = stripTerminalSequences(task.memBuffer).replace(/\r/g, "");
    const allLines = cleaned.split("\n").map((line) => replaceControlCharacters(line));
    while (allLines.length > 0 && allLines[allLines.length - 1].trim() === "") allLines.pop();
    const tail = allLines.slice(-TASK_PANEL_MAX_LOG_LINES);
    const body =
      tail.length > 0
        ? tail.map((line) => `  ${theme.fg("dim", line.slice(0, TASK_PANEL_MAX_LINE_CHARS))}`)
        : [`  ${theme.fg("dim", "(no output)")}`];
    const hint = theme.fg(
      "dim",
      `last ${tail.length} line(s) · auto-closes in ${Math.round(ttlMs / 1000)}s · /tasks hide`,
    );
    return [header, ...body, hint];
  }

  function clearTaskPanel(ctx?: ExtensionContext | null) {
    if (taskPanelTimer) {
      clearTimeout(taskPanelTimer);
      taskPanelTimer = null;
    }
    if (!taskPanelVisible) return;
    taskPanelVisible = false;
    try {
      const current = ctx ?? latestCtx;
      if (current?.hasUI) current.ui.setWidget(TASK_PANEL_KEY, undefined);
    } catch {
      // Session may be closing
    }
  }

  function showTaskPanel(
    ctx: ExtensionContext,
    buildLines: (theme: Theme, width: number) => string[],
    ttlMs: number,
  ) {
    if (!ctx.hasUI) return;
    latestCtx = ctx;
    if (taskPanelTimer) {
      clearTimeout(taskPanelTimer);
      taskPanelTimer = null;
    }
    taskPanelVisible = true;

    try {
      ctx.ui.setWidget(TASK_PANEL_KEY, (_tui, theme) => ({
        render(width: number): string[] {
          const safeWidth = Math.max(1, width);
          return buildLines(theme, safeWidth).map((line) => truncateToWidth(line, safeWidth, "…"));
        },
        invalidate() {},
      }));
    } catch {
      taskPanelVisible = false;
      return;
    }

    taskPanelTimer = setTimeout(() => {
      taskPanelTimer = null;
      taskPanelVisible = false;
      try {
        const current = latestCtx;
        if (current?.hasUI) current.ui.setWidget(TASK_PANEL_KEY, undefined);
      } catch {
        // Session may be closing
      }
    }, ttlMs);
  }

  function notifyTaskCompletion(task: BackgroundTask) {
    if (shuttingDown || !notifyOnComplete || task.notified || !task.isBackground) return;
    task.notified = true;

    const elapsed = formatDuration((task.finishedAt ?? Date.now()) - task.startedAt);
    const { text: tailText } = truncateOutputText(task.memBuffer);
    const statusLine =
      task.status === "killed"
        ? `killed (${task.signal ?? "SIGTERM"})`
        : `exited with code ${task.exitCode ?? 0}`;

    const summary = [
      `Background task \`${task.id}\` ${statusLine} after ${elapsed}.`,
      `Command: \`${task.command}\``,
      `Log: ${task.logPath}`,
      "",
      "Tail output:",
      "```",
      tailText,
      "```",
    ].join("\n");

    const ctx = latestCtx;
    try {
      if (ctx && ctx.isIdle()) {
        pi.sendMessage(
          {
            customType: "background-task-done",
            content: summary,
            display: true,
            details: { taskId: task.id, exitCode: task.exitCode, status: task.status },
          },
          { triggerTurn: true },
        );
      } else {
        pi.sendMessage(
          {
            customType: "background-task-done",
            content: summary,
            display: true,
            details: { taskId: task.id, exitCode: task.exitCode, status: task.status },
          },
          { deliverAs: "followUp", triggerTurn: true },
        );
      }
    } catch {
      // Ignore if session is closing
    }
  }

  function spawnTask(command: string, cwd: string, isBackground: boolean): BackgroundTask {
    ensureLogDir();
    taskCounter += 1;
    const id = `task-${taskCounter}`;
    const logPath = join(sessionLogDir, `${id}.log`);
    const logStream = createWriteStream(logPath, { flags: "a" });

    const child = spawn("bash", ["-c", command], {
      cwd,
      env: process.env,
      detached: true,
      stdio: ["pipe", "pipe", "pipe"],
    });

    const task: BackgroundTask = {
      id,
      command,
      cwd,
      pid: child.pid,
      status: "running",
      exitCode: null,
      signal: null,
      startedAt: Date.now(),
      finishedAt: null,
      logPath,
      logStream,
      memBuffer: "",
      readOffset: 0,
      child,
      isBackground,
      notified: false,
      exitWaiters: [],
    };

    tasks.set(id, task);

    const onChunk = (chunk: Buffer) => {
      const str = chunk.toString("utf-8");
      appendMemBuffer(task, str);
      if (!logStream.destroyed) {
        logStream.write(chunk);
      }
    };

    child.stdout?.on("data", onChunk);
    child.stderr?.on("data", onChunk);

    const finalize = (code: number | null, sig: NodeJS.Signals | null) => {
      if (task.status === "running") {
        task.status = sig && task.status !== "exited" ? "killed" : "exited";
        task.exitCode = code;
        task.signal = sig;
        task.finishedAt = Date.now();
      }
      if (!logStream.destroyed) {
        logStream.end();
      }
      const waiters = task.exitWaiters.splice(0, task.exitWaiters.length);
      for (const resolve of waiters) resolve();
      updateStatusBar(latestCtx);
      if (task.isBackground) {
        notifyTaskCompletion(task);
      }
    };

    child.on("close", (code, sig) => finalize(code, sig));
    child.on("error", (err) => {
      appendMemBuffer(task, `\n[spawn error: ${err.message}]\n`);
      finalize(1, null);
    });

    if (isBackground) {
      updateStatusBar(latestCtx);
    }

    return task;
  }

  function readIncrementalOutput(task: BackgroundTask, fullTail = false): string {
    try {
      const stat = statSync(task.logPath);
      if (fullTail) {
        task.readOffset = stat.size;
        return task.memBuffer;
      }
      if (stat.size <= task.readOffset) {
        return "";
      }
      const buf = readFileSync(task.logPath);
      const slice = buf.subarray(task.readOffset);
      task.readOffset = buf.length;
      return slice.toString("utf-8");
    } catch {
      return fullTail ? task.memBuffer : "";
    }
  }

  function detachCurrentForeground(ctx?: ExtensionContext): string | null {
    const ids = Array.from(activeForegroundIds);
    if (ids.length === 0) return null;
    const detached: string[] = [];
    for (const id of ids) {
      const task = tasks.get(id);
      if (task?.detachForeground) {
        task.detachForeground("Detached to background by user");
        detached.push(id);
      }
    }
    if (ctx) updateStatusBar(ctx);
    return detached.length > 0 ? detached.join(", ") : null;
  }

  // ── Lifecycle Hooks ──────────────────────────────────────────────────────

  pi.on("session_start", (_event, ctx) => {
    latestCtx = ctx;
    shuttingDown = false;
    updateStatusBar(ctx);
  });

  pi.on("input", (_event, ctx) => {
    grindCount = 0;
    lastTurnHadToolError = false;
    if (ctx.hasUI) ctx.ui.setStatus("grind", undefined);
    // Dismiss the ephemeral /tasks panel when the user submits a prompt.
    clearTaskPanel(ctx);
  });

  pi.on("agent_start", () => {
    lastTurnHadToolError = false;
  });

  pi.on("tool_result", (event) => {
    lastTurnHadToolError = Boolean(event.isError);
  });

  pi.on("before_agent_start", (event) => {
    if (autoBgSeconds <= 0 && !grindEnabled) return;
    const notes: string[] = [];
    if (autoBgSeconds > 0) {
      notes.push(
        `Non-blocking bash is active: commands still running after ${autoBgSeconds}s auto-move to background. Pass \`background: true\` proactively for dev servers, watchers, or long builds, and use \`task_status\` / \`task_wait\` / \`task_kill\` to manage them.`,
      );
    }
    if (grindEnabled) {
      notes.push(
        `Autonomous recovery is active: if a command fails or times out, diagnose the error and try another approach rather than stopping early.`,
      );
    }
    return {
      systemPrompt: `${event.systemPrompt}\n\n${notes.join("\n")}`,
    };
  });

  pi.on("agent_before_settle", (event, ctx) => {
    if (!grindEnabled || event.outcome !== "completed") {
      if (ctx.hasUI) ctx.ui.setStatus("grind", undefined);
      return;
    }
    if (!lastTurnHadToolError) {
      grindCount = 0;
      if (ctx.hasUI) ctx.ui.setStatus("grind", undefined);
      return;
    }
    if (grindCount >= MAX_GRIND_RETRIES) {
      grindCount = 0;
      if (ctx.hasUI) ctx.ui.setStatus("grind", undefined);
      return;
    }
    grindCount += 1;
    lastTurnHadToolError = false;
    if (ctx.hasUI) ctx.ui.setStatus("grind", `↻ grind ${grindCount}/${MAX_GRIND_RETRIES}`);
    return {
      entries: [
        ...event.entries,
        {
          type: "custom_message",
          customType: "grind-continue",
          content: `[Auto-grind ${grindCount}/${MAX_GRIND_RETRIES}] The previous tool call failed or timed out. Diagnose the cause, fix or try an alternative approach, and verify before concluding.`,
          display: false,
        },
      ],
      continue: true,
    };
  });

  pi.on("session_shutdown", () => {
    shuttingDown = true;
    clearTaskPanel();
    for (const task of tasks.values()) {
      if (task.status === "running") {
        task.notified = true;
        killProcessGroup(task, "SIGTERM");
      }
    }
  });

  // Periodic status refresh while background tasks are running
  let statusInterval: ReturnType<typeof setInterval> | null = null;
  pi.on("session_start", () => {
    if (statusInterval) clearInterval(statusInterval);
    statusInterval = setInterval(() => {
      if (latestCtx && Array.from(tasks.values()).some((t) => t.isBackground && t.status === "running")) {
        updateStatusBar(latestCtx);
      }
    }, 2000);
  });
  pi.on("session_shutdown", () => {
    if (statusInterval) {
      clearInterval(statusInterval);
      statusInterval = null;
    }
  });

  // ── Shortcut & Commands ──────────────────────────────────────────────────

  pi.registerShortcut("ctrl+shift+b", {
    description: "Move running foreground bash command to background",
    handler: async (ctx) => {
      latestCtx = ctx;
      const detached = detachCurrentForeground(ctx);
      if (detached) {
        ctx.ui.notify(`Moved ${detached} to background`, "info");
      } else {
        ctx.ui.notify("No foreground bash command is currently running", "info");
      }
    },
  });

  pi.registerCommand("bg", {
    description: "Move the currently running foreground bash command to background",
    handler: async (_args, ctx) => {
      latestCtx = ctx;
      const detached = detachCurrentForeground(ctx);
      if (detached) {
        ctx.ui.notify(`Moved ${detached} to background`, "info");
      } else {
        ctx.ui.notify("No foreground bash command is currently running", "info");
      }
    },
  });

  pi.registerCommand("grind", {
    description: "Toggle autonomous error-recovery loop (default: on): /grind [on | off | status]",
    handler: async (args, ctx) => {
      latestCtx = ctx;
      const arg = args.trim().toLowerCase();
      if (arg === "on") grindEnabled = true;
      else if (arg === "off") grindEnabled = false;
      else if (arg === "toggle" || arg === "") {
        if (arg === "toggle") grindEnabled = !grindEnabled;
      } else if (arg !== "status") {
        ctx.ui.notify("Usage: /grind [on | off | toggle | status]", "warning");
        return;
      }
      ctx.ui.notify(
        `Grind mode: ${grindEnabled ? `on (auto-continues on tool failures, max ${MAX_GRIND_RETRIES})` : "off"}`,
        "info",
      );
    },
  });

  pi.registerCommand("tasks", {
    description:
      "Manage background tasks: /tasks [list | log <id> | hide | kill <id|all> | timeout <secs> | clear | notify <on|off>]",
    handler: async (args, ctx) => {
      latestCtx = ctx;
      const parts = args.trim().split(/\s+/).filter(Boolean);
      const sub = parts[0] ?? "list";

      if (sub === "list") {
        if (ctx.mode !== "tui") {
          const list = getTaskList();
          if (list.length === 0) {
            ctx.ui.notify("No background tasks.", "info");
            return;
          }
          const lines = list.map((t) => {
            const elapsed = formatDuration((t.finishedAt ?? Date.now()) - t.startedAt);
            const status =
              t.status === "running"
                ? `RUNNING (pid ${t.pid ?? "?"})`
                : t.status === "killed"
                  ? `KILLED (${t.signal ?? "SIGTERM"})`
                  : `EXITED (${t.exitCode ?? 0})`;
            return `${t.id} | ${status} | ${elapsed} | ${t.command}`;
          });
          ctx.ui.notify(lines.join("\n"), "info");
          return;
        }
        showTaskPanel(
          ctx,
          (theme, width) => buildTaskListLines(theme, width, TASK_PANEL_LIST_TTL_MS),
          TASK_PANEL_LIST_TTL_MS,
        );
        return;
      }

      if (sub === "hide") {
        clearTaskPanel(ctx);
        return;
      }
      if (sub === "kill") {
        const target = parts[1];
        if (!target) {
          ctx.ui.notify("Usage: /tasks kill <task-id|all>", "warning");
          return;
        }
        if (target === "all") {
          let count = 0;
          for (const t of tasks.values()) {
            if (t.status === "running") {
              t.notified = true;
              t.status = "killed";
              t.finishedAt = Date.now();
              killProcessGroup(t, "SIGTERM");
              count += 1;
            }
          }
          updateStatusBar(ctx);
          ctx.ui.notify(`Killed ${count} running task(s).`, "info");
          return;
        }
        const task = tasks.get(target);
        if (!task) {
          ctx.ui.notify(`Unknown task: ${target}`, "error");
          return;
        }
        if (task.status !== "running") {
          ctx.ui.notify(`${target} is already ${task.status}.`, "info");
          return;
        }
        task.notified = true;
        task.status = "killed";
        task.finishedAt = Date.now();
        killProcessGroup(task, "SIGTERM");
        updateStatusBar(ctx);
        ctx.ui.notify(`Killed ${target}.`, "info");
        return;
      }

      if (sub === "log") {
        const target = parts[1];
        const task = target ? tasks.get(target) : Array.from(tasks.values()).pop();
        if (!task) {
          ctx.ui.notify(target ? `Unknown task: ${target}` : "No tasks found.", "warning");
          return;
        }
        if (ctx.mode !== "tui") {
          const { text } = truncateOutputText(task.memBuffer);
          ctx.ui.notify(`[${task.id}] ${task.command}\n${text}`, "info");
          return;
        }
        showTaskPanel(
          ctx,
          (theme) => buildTaskLogLines(task, theme, TASK_PANEL_LOG_TTL_MS),
          TASK_PANEL_LOG_TTL_MS,
        );
        return;
      }

      if (sub === "timeout") {
        const secs = Number(parts[1]);
        if (!Number.isFinite(secs) || secs < 0) {
          ctx.ui.notify(`Auto-background timeout is currently ${autoBgSeconds}s (0 = disabled). Usage: /tasks timeout <secs>`, "info");
          return;
        }
        autoBgSeconds = secs;
        ctx.ui.notify(
          secs === 0
            ? "Auto-backgrounding disabled (use background: true or Ctrl+Shift+B)."
            : `Auto-background timeout set to ${secs}s.`,
          "info",
        );
        return;
      }

      if (sub === "notify") {
        const mode = parts[1];
        if (mode === "on") notifyOnComplete = true;
        else if (mode === "off") notifyOnComplete = false;
        ctx.ui.notify(`Background task completion notifications: ${notifyOnComplete ? "on" : "off"}`, "info");
        return;
      }

      if (sub === "clear") {
        clearTaskPanel(ctx);
        let cleared = 0;
        for (const [id, t] of tasks.entries()) {
          if (t.status !== "running") {
            tasks.delete(id);
            cleared += 1;
          }
        }
        updateStatusBar(ctx);
        ctx.ui.notify(`Cleared ${cleared} finished task(s).`, "info");
        return;
      }

      ctx.ui.notify(
        "Usage: /tasks [list | log <id> | hide | kill <id|all> | timeout <secs> | notify <on|off> | clear]",
        "info",
      );
    },
  });

  // ── Tool: bash (non-blocking override) ───────────────────────────────────

  // Signal to tool-renderer.ts so it does not overwrite this bash registration.
  (globalThis as Record<string, unknown>).__piBashOverridden = true;

  const bashParams = Type.Object({
    command: Type.String({ description: "Shell command to execute" }),
    timeout: Type.Optional(
      Type.Number({ description: "Hard kill timeout in seconds (kills process if exceeded)" }),
    ),
    background: Type.Optional(
      Type.Boolean({
        description:
          "If true, spawn immediately in the background and return a task_id without waiting. Use for dev servers, watchers, or long builds.",
      }),
    ),
    wait_seconds: Type.Optional(
      Type.Number({
        description:
          "Max seconds to wait before auto-moving to a background task (default: 30, 0 = wait until exit). Prevents blocking the agent on stuck commands.",
      }),
    ),
  });

  pi.registerTool({
    name: "bash",
    label: "bash",
    description:
      "Execute a bash command. Long-running or stuck commands automatically move to the background after wait_seconds (default 30s) and return a task_id so you are never blocked; pass background: true to start in the background immediately. Manage background tasks with task_status, task_wait, task_kill, and task_input.",
    parameters: bashParams,
    renderShell: "self",

    async execute(_toolCallId, params, signal, onUpdate, ctx) {
      latestCtx = ctx;
      const { command, timeout, background } = params;
      const waitSecs = params.wait_seconds ?? autoBgSeconds;

      // Immediate background mode
      if (background) {
        const task = spawnTask(command, ctx.cwd, true);
        return {
          content: [
            {
              type: "text",
              text: [
                `Started background task ${task.id} (PID ${task.pid ?? "unknown"}).`,
                `Log: ${task.logPath}`,
                `Use task_status, task_wait, task_input, or task_kill to manage it. You will be notified when it exits.`,
              ].join("\n"),
            },
          ],
          details: { taskId: task.id, pid: task.pid, background: true } as unknown as BashToolDetails,
        };
      }

      if (signal?.aborted) {
        throw new Error("Command aborted");
      }

      const task = spawnTask(command, ctx.cwd, false);
      activeForegroundIds.add(task.id);

      let lastUpdateAt = 0;
      let updateTimer: ReturnType<typeof setTimeout> | null = null;
      let settled = false;

      const emitUpdate = () => {
        if (!onUpdate || settled) return;
        lastUpdateAt = Date.now();
        const { text, truncation } = truncateOutputText(task.memBuffer);
        onUpdate({
          content: [{ type: "text", text }],
          details: truncation ? ({ truncation } as unknown as BashToolDetails) : undefined,
        });
      };

      const scheduleUpdate = () => {
        if (!onUpdate || settled) return;
        const delay = UPDATE_THROTTLE_MS - (Date.now() - lastUpdateAt);
        if (delay <= 0) {
          if (updateTimer) {
            clearTimeout(updateTimer);
            updateTimer = null;
          }
          emitUpdate();
          return;
        }
        if (!updateTimer) {
          updateTimer = setTimeout(() => {
            updateTimer = null;
            emitUpdate();
          }, delay);
        }
      };

      const onDataListener = () => scheduleUpdate();
      task.child.stdout?.on("data", onDataListener);
      task.child.stderr?.on("data", onDataListener);

      return new Promise((resolve, reject) => {
        let autoBgTimer: ReturnType<typeof setTimeout> | null = null;
        let hardTimeoutTimer: ReturnType<typeof setTimeout> | null = null;

        const cleanupForeground = () => {
          settled = true;
          activeForegroundIds.delete(task.id);
          task.detachForeground = undefined;
          task.child.stdout?.off("data", onDataListener);
          task.child.stderr?.off("data", onDataListener);
          if (updateTimer) clearTimeout(updateTimer);
          if (autoBgTimer) clearTimeout(autoBgTimer);
          if (hardTimeoutTimer) clearTimeout(hardTimeoutTimer);
          signal?.removeEventListener("abort", onAbort);
        };

        const promoteToBackground = (reason: string) => {
          if (settled) return;
          cleanupForeground();
          task.isBackground = true;
          task.readOffset = Buffer.byteLength(task.memBuffer, "utf-8");
          updateStatusBar(latestCtx);

          const { text } = truncateOutputText(task.memBuffer);
          const msg = [
            text !== "(no output)" ? `${text}\n\n` : "",
            `[${reason}] Moved to background as ${task.id} (PID ${task.pid ?? "unknown"}).`,
            `Log: ${task.logPath}`,
            `Use task_status, task_wait, task_input, or task_kill to inspect or stop it.`,
          ]
            .filter(Boolean)
            .join("\n");

          resolve({
            content: [{ type: "text", text: msg }],
            details: { taskId: task.id, pid: task.pid, background: true } as unknown as BashToolDetails,
          });
        };

        task.detachForeground = promoteToBackground;

        const onAbort = () => {
          if (settled) return;
          cleanupForeground();
          task.notified = true;
          task.status = "killed";
          task.finishedAt = Date.now();
          killProcessGroup(task, "SIGTERM");
          const { text } = truncateOutputText(task.memBuffer);
          reject(new Error(text !== "(no output)" ? `${text}\n\nCommand aborted` : "Command aborted"));
        };

        signal?.addEventListener("abort", onAbort, { once: true });

        if (waitSecs > 0) {
          autoBgTimer = setTimeout(() => {
            promoteToBackground(`Still running after ${waitSecs}s`);
          }, waitSecs * 1000);
        }

        if (timeout !== undefined && Number.isFinite(timeout) && timeout > 0) {
          hardTimeoutTimer = setTimeout(() => {
            if (settled) return;
            cleanupForeground();
            task.notified = true;
            task.status = "killed";
            task.finishedAt = Date.now();
            killProcessGroup(task, "SIGTERM");
            const { text } = truncateOutputText(task.memBuffer);
            reject(
              new Error(
                text !== "(no output)"
                  ? `${text}\n\nCommand timed out after ${timeout} seconds`
                  : `Command timed out after ${timeout} seconds`,
              ),
            );
          }, timeout * 1000);
        }

        const onExit = () => {
          if (settled) return;
          cleanupForeground();
          // Foreground exit: no background notification needed
          task.notified = true;
          const { text, truncated, truncation } = truncateOutputText(task.memBuffer);
          const details = truncation ? ({ truncation } as unknown as BashToolDetails) : undefined;
          const code = task.exitCode ?? 0;

          if (code !== 0) {
            const errText =
              text !== "(no output)"
                ? `${text}\n\nCommand exited with code ${code}`
                : `Command exited with code ${code}`;
            resolve({
              content: [{ type: "text", text: errText }],
              details,
              isError: true,
            });
            return;
          }

          resolve({
            content: [{ type: "text", text: truncated ? text : text }],
            details,
          });
        };

        if (task.status !== "running") {
          onExit();
        } else {
          task.exitWaiters.push(onExit);
        }
      });
    },

    renderCall(args, theme) {
      let text = theme.fg("accent", `$ ${args.command}`);
      if (args.background) text += theme.fg("dim", " [bg]");
      else if (args.wait_seconds !== undefined) text += theme.fg("dim", ` (wait ${args.wait_seconds}s)`);
      if (args.timeout) text += theme.fg("dim", ` (timeout ${args.timeout}s)`);
      return new Text(text, 0, 0);
    },

    renderResult(result, { expanded, isPartial }, theme) {
      if (isPartial) {
        return new Text(theme.fg("muted", "running… (Ctrl+Shift+B to background)"), 0, 0);
      }

      const content = result.content[0];
      const output = content?.type === "text" ? content.text : "";
      const details = result.details as (BashToolDetails & { taskId?: string; background?: boolean }) | undefined;

      if (details?.background && details?.taskId) {
        return new Text(
          theme.fg("warning", `backgrounded → ${details.taskId}`) +
            theme.fg("dim", " (/tasks to inspect)"),
          0,
          0,
        );
      }

      const exitMatch = output.match(/Command exited with code (\d+)/);
      const exitCode = exitMatch ? parseInt(exitMatch[1], 10) : null;
      const lineCount = output.split("\n").filter((l) => l.trim()).length;

      let text = "";
      if (exitCode === 0 || exitCode === null) {
        text += theme.fg("success", "done");
      } else {
        text += theme.fg("error", `exit ${exitCode}`);
      }
      text += theme.fg("dim", ` (${lineCount} lines)`);

      if (details?.truncation?.truncated) {
        text += theme.fg("dim", " [truncated]");
      }

      if (expanded) {
        for (const line of output.split("\n").slice(0, 20)) {
          text += `\n${theme.fg("dim", line)}`;
        }
        if (output.split("\n").length > 20) {
          text += `\n${theme.fg("dim", "... more output")}`;
        }
      } else if (lineCount > 0) {
        text += theme.fg("dim", " (Ctrl+O to expand)");
      }

      return new Text(text, 0, 0);
    },
  });

  // ── Tool: task_status ────────────────────────────────────────────────────

  pi.registerTool({
    name: "task_status",
    label: "task_status",
    description:
      "Check status and output of background tasks. Pass task_id for a specific task's status and output, or omit task_id to list all tasks.",
    parameters: Type.Object({
      task_id: Type.Optional(Type.String({ description: "Task ID (e.g. task-1). Omit to list all tasks." })),
      incremental: Type.Optional(
        Type.Boolean({
          description: "If true, return only new output since the last check (default: false, returns tail).",
        }),
      ),
    }),
    renderShell: "self",

    async execute(_toolCallId, params) {
      if (!params.task_id) {
        const list = Array.from(tasks.values()).filter((t) => t.isBackground || t.status === "running");
        if (list.length === 0) {
          return { content: [{ type: "text", text: "No background tasks." }], details: {} };
        }
        const lines = list.map((t) => {
          const elapsed = formatDuration((t.finishedAt ?? Date.now()) - t.startedAt);
          const status =
            t.status === "running"
              ? `running (pid ${t.pid ?? "?"})`
              : t.status === "killed"
                ? `killed (${t.signal ?? "SIGTERM"})`
                : `exited (${t.exitCode ?? 0})`;
          return `- ${t.id}: ${status} | ${elapsed} | ${t.command}`;
        });
        return { content: [{ type: "text", text: lines.join("\n") }], details: { count: list.length } };
      }

      const task = tasks.get(params.task_id);
      if (!task) {
        return {
          content: [{ type: "text", text: `Task not found: ${params.task_id}` }],
          details: { error: true },
          isError: true,
        };
      }

      const elapsed = formatDuration((task.finishedAt ?? Date.now()) - task.startedAt);
      const raw = readIncrementalOutput(task, !params.incremental);
      const { text: outText } = raw
        ? truncateOutputText(raw)
        : { text: params.incremental ? "(no new output)" : "(no output)" };

      const header = [
        `Task: ${task.id}`,
        `Status: ${task.status}${task.exitCode !== null ? ` (exit code ${task.exitCode})` : ""}${task.signal ? ` (${task.signal})` : ""}`,
        `Elapsed: ${elapsed}`,
        `PID: ${task.pid ?? "unknown"}`,
        `Log: ${task.logPath}`,
        `Command: ${task.command}`,
        "",
        outText,
      ].join("\n");

      return {
        content: [{ type: "text", text: header }],
        details: { taskId: task.id, status: task.status, exitCode: task.exitCode },
      };
    },

    renderCall(args, theme) {
      return new Text(
        theme.fg("accent", args.task_id ? `task_status ${args.task_id}` : "task_status (all)"),
        0,
        0,
      );
    },
  });

  // ── Tool: task_wait ──────────────────────────────────────────────────────

  pi.registerTool({
    name: "task_wait",
    label: "task_wait",
    description:
      "Wait up to `seconds` (default 15, max 30) for a background task to exit, returning its status and output. Never blocks indefinitely.",
    parameters: Type.Object({
      task_id: Type.String({ description: "Task ID to wait for" }),
      seconds: Type.Optional(Type.Number({ description: "Max seconds to wait (default 15, max 30)" })),
    }),
    renderShell: "self",

    async execute(_toolCallId, params, signal) {
      const task = tasks.get(params.task_id);
      if (!task) {
        return {
          content: [{ type: "text", text: `Task not found: ${params.task_id}` }],
          details: { error: true },
          isError: true,
        };
      }

      const waitSecs = Math.min(Math.max(params.seconds ?? 15, 0.5), MAX_WAIT_TOOL_SECONDS);

      if (task.status === "running") {
        await new Promise<void>((resolve) => {
          let timer: ReturnType<typeof setTimeout> | null = null;
          const done = () => {
            if (timer) clearTimeout(timer);
            signal?.removeEventListener("abort", done);
            resolve();
          };
          timer = setTimeout(done, waitSecs * 1000);
          signal?.addEventListener("abort", done, { once: true });
          task.exitWaiters.push(done);
        });
      }

      const elapsed = formatDuration((task.finishedAt ?? Date.now()) - task.startedAt);
      const { text: outText } = truncateOutputText(task.memBuffer);
      const statusText =
        task.status === "running"
          ? `${task.id} is still running after ${elapsed}.`
          : `${task.id} ${task.status}${task.exitCode !== null ? ` (exit code ${task.exitCode})` : ""} after ${elapsed}.`;

      return {
        content: [{ type: "text", text: `${statusText}\n\n${outText}` }],
        details: { taskId: task.id, status: task.status, exitCode: task.exitCode },
      };
    },

    renderCall(args, theme) {
      return new Text(theme.fg("accent", `task_wait ${args.task_id}`), 0, 0);
    },
  });

  // ── Tool: task_kill ──────────────────────────────────────────────────────

  pi.registerTool({
    name: "task_kill",
    label: "task_kill",
    description: "Terminate a running background task (or 'all' running tasks).",
    parameters: Type.Object({
      task_id: Type.String({ description: "Task ID to kill, or 'all'" }),
      force: Type.Optional(Type.Boolean({ description: "Use SIGKILL instead of SIGTERM" })),
    }),
    renderShell: "self",

    async execute(_toolCallId, params) {
      const sig: NodeJS.Signals = params.force ? "SIGKILL" : "SIGTERM";

      if (params.task_id === "all") {
        const killed: string[] = [];
        for (const t of tasks.values()) {
          if (t.status === "running") {
            t.notified = true;
            t.status = "killed";
            t.signal = sig;
            t.finishedAt = Date.now();
            killProcessGroup(t, sig);
            killed.push(t.id);
          }
        }
        updateStatusBar(latestCtx);
        return {
          content: [
            {
              type: "text",
              text: killed.length > 0 ? `Killed (${sig}): ${killed.join(", ")}` : "No running tasks to kill.",
            },
          ],
          details: { killed },
        };
      }

      const task = tasks.get(params.task_id);
      if (!task) {
        return {
          content: [{ type: "text", text: `Task not found: ${params.task_id}` }],
          details: { error: true },
          isError: true,
        };
      }
      if (task.status !== "running") {
        return {
          content: [{ type: "text", text: `Task ${task.id} is already ${task.status}.` }],
          details: { taskId: task.id, status: task.status },
        };
      }

      task.notified = true;
      task.status = "killed";
      task.signal = sig;
      task.finishedAt = Date.now();
      killProcessGroup(task, sig);
      updateStatusBar(latestCtx);

      return {
        content: [{ type: "text", text: `Sent ${sig} to ${task.id} (PID ${task.pid ?? "unknown"}).` }],
        details: { taskId: task.id, signal: sig },
      };
    },

    renderCall(args, theme) {
      return new Text(theme.fg("accent", `task_kill ${args.task_id}`), 0, 0);
    },
  });

  // ── Tool: task_input ─────────────────────────────────────────────────────

  pi.registerTool({
    name: "task_input",
    label: "task_input",
    description: "Write text to stdin of a running background task (appends newline unless newline: false).",
    parameters: Type.Object({
      task_id: Type.String({ description: "Running task ID" }),
      input: Type.String({ description: "Text to write to stdin" }),
      newline: Type.Optional(Type.Boolean({ description: "Append trailing newline (default: true)" })),
    }),
    renderShell: "self",

    async execute(_toolCallId, params) {
      const task = tasks.get(params.task_id);
      if (!task) {
        return {
          content: [{ type: "text", text: `Task not found: ${params.task_id}` }],
          details: { error: true },
          isError: true,
        };
      }
      if (task.status !== "running" || !task.child.stdin || task.child.stdin.destroyed) {
        return {
          content: [{ type: "text", text: `Task ${task.id} is not accepting stdin (${task.status}).` }],
          details: { error: true },
          isError: true,
        };
      }
      const payload = params.newline === false ? params.input : `${params.input}\n`;
      task.child.stdin.write(payload);
      return {
        content: [{ type: "text", text: `Sent ${payload.length} bytes to ${task.id} stdin.` }],
        details: { taskId: task.id },
      };
    },

    renderCall(args, theme) {
      return new Text(theme.fg("accent", `task_input ${args.task_id}`), 0, 0);
    },
  });
}
