import { spawn } from "node:child_process";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

const extensionRoot = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const sourceRoot = process.env.MX_RUST_SOURCE_ROOT || extensionRoot;
const observer = `${sourceRoot}/bin/mx-native-observe.sh`;
const delegationTools = new Set(
  (process.env.MX_PI_DELEGATION_TOOLS || "agent,subagent,spawn_agent,delegate_task")
    .split(",")
    .map((name) => name.trim())
    .filter(Boolean),
);

function observe(
  event: "start" | "result" | "interrupted" | "reconcile" | "activity",
  payload: object,
  awaitCompletion = false,
): Promise<void> | void {
  const run = new Promise<void>((resolveRun) => {
    const child = spawn(observer, ["--provider", "pi", "--event", event], {
      env: process.env,
      stdio: ["pipe", "ignore", "ignore"],
    });
    const timeout = setTimeout(() => {
      child.kill("SIGKILL");
      resolveRun();
    }, 5000);
    child.on("error", () => {
      clearTimeout(timeout);
      resolveRun();
    });
    child.on("close", () => {
      clearTimeout(timeout);
      resolveRun();
    });
    child.stdin.on("error", () => {});
    child.stdin.end(JSON.stringify(payload));
  });
  if (awaitCompletion) return run;
  void run;
}

export default function (pi: ExtensionAPI) {
  function binding(ctx: ExtensionContext) {
    if (!process.env.MX_TASK_ID || !ctx.isProjectTrusted?.()) return;
    return {
      cwd: ctx.cwd,
      session_id: ctx.sessionManager.getSessionId(),
      transcript_path: ctx.sessionManager.getSessionFile(),
      leaf_id: ctx.sessionManager.getLeafId(),
    };
  }

  pi.on?.("session_start", async (event, ctx) => {
    await observe("reconcile", { ...event, ...binding(ctx) }, true);
  });

  if (process.env.MX_TASK_ID) {
    // Serialize writes and coalesce pending updates. Only send session
    // coordinates, never Pi messages, arguments or reasoning.
    let pending: ReturnType<typeof binding>;
    let writing = false;
    async function refresh(_event: unknown, ctx: ExtensionContext) {
      pending = binding(ctx);
      if (writing) return;
      writing = true;
      while (pending) {
        const latest = pending;
        pending = undefined;
        await observe("activity", latest, true);
      }
      writing = false;
    }
    pi.on("message_end", refresh);
    pi.on("agent_end", refresh);
    pi.on("session_tree", refresh);
  }

  pi.on("tool_call", (event) => {
    if (event.type !== "tool_call" || !delegationTools.has(event.toolName)) return {};
    observe("start", {
      turn_id: event.toolCallId,
      tool_name: event.toolName,
    });
    return {};
  });

  pi.on("tool_result", (event) => {
    if (event.type !== "tool_result" || !delegationTools.has(event.toolName)) return;
    observe(event.isError ? "interrupted" : "result", {
      turn_id: event.toolCallId,
      tool_name: event.toolName,
    });
  });
}
