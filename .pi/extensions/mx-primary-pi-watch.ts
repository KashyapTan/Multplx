// Multplx primary watcher bridge for Pi.
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync, unlinkSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { ExtensionAPI, ExtensionContext, Theme } from "@earendil-works/pi-coding-agent";
import { Box, Container, Text, type Component } from "@earendil-works/pi-tui";
import { Type } from "typebox";
import {
  type CalmPresentationState,
  calmTranscriptClassIsVisible,
  MULTPLX_CALM_PRESENTATION_EVENT,
} from "./lib/mx-calm-visibility.ts";
import { encodeMultplxOperationalInput } from "./lib/mx-operational-input.ts";

type ArmResult = {
  ok: boolean;
  message: string;
};

type LockOwnership = "owned" | "missing" | "other";

type RelayedEvents = Record<string, number>;

type CloseClassification = {
  kind: "actionable" | "failure";
  message: string;
  events?: RelayedEvents;
};

type PendingRelay = {
  content: string;
  events: RelayedEvents;
  attempt: number;
  observing: boolean;
  recoveryNeeded: boolean;
  timer?: ReturnType<typeof setTimeout>;
};

const relayedEventsPrefix = "relayed-wake-events: ";

type WatchToolShellState = {
  shell?: Box;
  call?: Component;
  result?: Component;
};

type WatchToolRenderContext = {
  isError: boolean;
  isPartial: boolean;
};

function refreshWatchToolShell(
  state: WatchToolShellState,
  theme: Theme,
  context: WatchToolRenderContext,
): Box {
  const background = context.isPartial
    ? (text: string) => theme.bg("toolPendingBg", text)
    : context.isError
      ? (text: string) => theme.bg("toolErrorBg", text)
      : (text: string) => theme.bg("toolSuccessBg", text);
  const shell = state.shell ?? new Box(1, 1, background);
  state.shell = shell;
  shell.setBgFn(background);
  shell.clear();
  if (state.call) shell.addChild(state.call);
  if (state.result) shell.addChild(state.result);
  return shell;
}

const extensionFile = fileURLToPath(import.meta.url);
const extensionDir = dirname(extensionFile);
const root = resolve(extensionDir, "../..");
const fmHome = process.env.MX_HOME || process.env.MX_ROOT_OVERRIDE || root;
const fmRoot = process.env.MX_ROOT_OVERRIDE || root;
const state = process.env.MX_STATE_OVERRIDE || `${fmHome}/state`;
const config = process.env.MX_CONFIG_OVERRIDE || `${fmHome}/config`;
const armScript = `${fmRoot}/bin/mx-watch-arm.sh`;
const failureMarker = `${state}/.pi-watch-failure`;
const statusScript = `${fmRoot}/bin/mx-supervision-instructions.sh`;
const marker = `${state}/.pi-watch-extension-loaded`;
const extensionVersion = `sha256:${createHash("sha256").update(readFileSync(extensionFile)).digest("hex")}`;
const retryBaseMs = positiveInteger("MX_WATCH_REARM_RETRY_BASE_MS", 250);
const retryMaxMs = positiveInteger("MX_WATCH_REARM_RETRY_MAX_MS", 4000);
const retryLimit = positiveInteger("MX_WATCH_REARM_RETRY_LIMIT", 5);
const armReadyTimeoutMs = positiveInteger("MX_PI_ARM_READY_TIMEOUT_MS", 12000);
const armRetireTimeoutMs = positiveInteger("MX_WATCH_ARM_RETIRE_TIMEOUT_MS", 1000);
const repairOnlyHint = "call mx_watch_arm_pi again only after a later notification says the cycle is missing, failed, or unhealthy";

let child: ChildProcess | null = null;
let retryTimer: ReturnType<typeof setTimeout> | null = null;
let retryFailures = 0;
let stopping = false;
let seq = 0;
let restoring = false;
let automaticStarted = false;
const armReadiness = new WeakMap<ChildProcess, Promise<boolean>>();
const armClose = new WeakMap<ChildProcess, Promise<void>>();

function positiveInteger(name: string, fallback: number): number {
  const value = Number(process.env[name]);
  if (!Number.isFinite(value) || value <= 0) return fallback;
  return Math.floor(value);
}

function parentPid(pid: string): string {
  const result = spawnSync("ps", ["-o", "ppid=", "-p", pid], { encoding: "utf8" });
  if (result.status !== 0) return "";
  return result.stdout.trim();
}

function pidAlive(pid: string): boolean {
  try {
    process.kill(Number(pid), 0);
    return true;
  } catch {
    return false;
  }
}

function lockOwnership(): LockOwnership {
  let lockPid = "";
  try {
    lockPid = readFileSync(`${state}/.lock`, "utf8").trim();
  } catch {
    return "missing";
  }
  if (!/^[0-9]+$/.test(lockPid) || lockPid === "1") return "other";
  let pid = String(process.pid);
  for (let i = 0; i < 8; i += 1) {
    if (pid === lockPid) return "owned";
    pid = parentPid(pid);
    if (!pid || pid === "1") break;
  }
  return pidAlive(lockPid) ? "other" : "missing";
}

function markLoaded(): void {
  if (lockOwnership() === "other") return;
  mkdirSync(state, { recursive: true });
  writeFileSync(marker, `${extensionVersion}\n${process.pid}\n`);
}

function actionableLine(output: string): string {
  const lines = output.split(/\r?\n/);
  return lines.find((line) => /^(signal:|stale:|check:|heartbeat($|:))/.test(line)) || "";
}

function parseRelayedEvents(output: string): RelayedEvents | undefined {
  const row = output.split(/\r?\n/).find((line) => line.startsWith(relayedEventsPrefix));
  if (!row) return undefined;
  const events: unknown = JSON.parse(row.slice(relayedEventsPrefix.length));
  if (!events || typeof events !== "object" || Array.isArray(events)) {
    throw new Error("invalid relayed wake group");
  }
  const entries = Object.entries(events);
  if (!entries.length || entries.length > 256 || entries.some(([id, generation]) =>
    !/^wake-\d{20}$/.test(id) || !Number.isSafeInteger(generation) || generation < 0
  )) {
    throw new Error("invalid relayed wake group");
  }
  return events as RelayedEvents;
}

function relayedWakeAlreadyHandled(message: string, events?: RelayedEvents): boolean {
  const legacy = /^signal: relayed parent outcomes ((?:wake-\d{20} ?)+)$/.exec(message);
  const entries = events ? Object.entries(events) : legacy?.[1]?.trim().split(" ").map((id) => [id, undefined] as const);
  return entries?.every(([id, generation]) => {
    try {
      const item = JSON.parse(readFileSync(`${state}/wake-inbox/${id}.json`, "utf8"));
      return item.schema === "mx-wake-inbox.v1"
        && item.event_id === id
        && (generation === undefined || item.disposition_history?.length === generation)
        && typeof item.acknowledged_at === "number";
    } catch {
      return false;
    }
  }) ?? false;
}

function userMessageText(message: { role: string; content?: unknown }): string | undefined {
  if (message.role !== "user") return undefined;
  if (typeof message.content === "string") return message.content;
  if (!Array.isArray(message.content)) return undefined;
  return message.content.filter((part) => part.type === "text").map((part) => part.text).join("\n");
}

function classifyClose(stdout: string, stderr: string, code: number | null, signal: NodeJS.Signals | null): CloseClassification {
  const combined = `${stdout}\n${stderr}`.trim();
  const reason = actionableLine(combined);
  if (reason) {
    try {
      return { kind: "actionable", message: reason, events: parseRelayedEvents(combined) };
    } catch {
      return { kind: "failure", message: "watcher: FAILED - invalid relayed wake group" };
    }
  }
  const healthy = combined.split(/\r?\n/).find((line) => /^watcher: healthy\b/.test(line));
  if (healthy) {
    return {
      kind: "failure",
      message: `watcher: FAILED - Pi extension arm child found an external healthy watcher instead of owning wake delivery\n${healthy}`,
    };
  }
  const failed = combined.split(/\r?\n/).find((line) => /^watcher: FAILED/.test(line));
  if (failed) return { kind: "failure", message: failed };
  if (signal) {
    return {
      kind: "failure",
      message: `watcher: FAILED - Pi extension arm child ended from ${signal}${combined ? `\n${combined}` : ""}`,
    };
  }
  if (code && code !== 0) {
    return {
      kind: "failure",
      message: `watcher: FAILED - mx-watch-arm.sh exited ${code}${combined ? `\n${combined}` : ""}`,
    };
  }
  return {
    kind: "failure",
    message: "watcher: FAILED - Pi extension arm cycle ended without an actionable reason",
  };
}

export default function (pi: ExtensionAPI) {
  let calmPresentation: CalmPresentationState = {
    active: false,
    stockExportRendering: false,
  };
  pi.events?.on?.(MULTPLX_CALM_PRESENTATION_EVENT, (data) => {
    const next = data as Partial<CalmPresentationState>;
    calmPresentation = {
      active: next.active === true,
      stockExportRendering: next.stockExportRendering === true,
    };
  });
  const calmHides = (itemClass: Parameters<typeof calmTranscriptClassIsVisible>[0]): boolean =>
    calmPresentation.active &&
    !calmPresentation.stockExportRendering &&
    !calmTranscriptClassIsVisible(itemClass);

  let notifyFailure: (message: string) => void = () => {};
  let latestContext: ExtensionContext | undefined;
  const relayed = new Map<string, PendingRelay>();

  function adoptContext(ctx: ExtensionContext | undefined): void {
    latestContext = ctx;
    notifyFailure = (message) => ctx?.ui?.notify?.(message, "warning");
  }

  function stopArm(): void {
    stopping = true;
    if (retryTimer) clearTimeout(retryTimer);
    retryTimer = null;
    for (const item of relayed.values()) clearTimeout(item.timer);
    relayed.clear();
    if (child) child.kill("SIGTERM");
    child = null;
  }

  const cleanupOnProcessExit = () => {
    stopArm();
  };
  process.once("exit", cleanupOnProcessExit);

  function wakeContent(message: string, events?: RelayedEvents): string {
    const group = events
      ? `\nWake group ${createHash("sha256").update(JSON.stringify(events)).digest("hex").slice(0, 32)}.`
      : "";
    return encodeMultplxOperationalInput(
      "watcher",
      `MULTPLX WATCHER WAKE: ${message}\n\nRun bin/mx-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.${group}`,
    );
  }

  function clearDeliveryFailure(): void {
    if ([...relayed.values()].some((item) => item.recoveryNeeded)) return;
    if (lockOwnership() !== "owned") return;
    try {
      if (readFileSync(failureMarker, "utf8").includes("delivery failed")) unlinkSync(failureMarker);
    } catch {}
  }

  async function sendWake(message: string): Promise<void> {
    await pi.sendUserMessage(wakeContent(message), { deliverAs: "followUp" });
    clearDeliveryFailure();
  }

  function retainFailure(message: string): void {
    mkdirSync(state, { recursive: true });
    writeFileSync(failureMarker, `${message}\n`);
  }

  function forgetRelay(item: PendingRelay): void {
    clearTimeout(item.timer);
    relayed.delete(item.content);
    clearDeliveryFailure();
  }

  function relayRecoveryNeeded(item: PendingRelay, detail: string): void {
    if (stopping || relayed.get(item.content) !== item) return;
    clearTimeout(item.timer);
    item.recoveryNeeded = true;
    const failure = `Pi follow-up delivery failed or remains unobserved: ${detail}. Durable wakes remain unfinished. Use /mx-watch-arm-pi to reconcile delivery.`;
    if (lockOwnership() === "owned") retainFailure(failure);
    notifyFailure(failure);
  }

  function recordRelayObservation(item: PendingRelay): void {
    clearTimeout(item.timer);
    item.observing = true;
    if (lockOwnership() !== "owned") {
      relayRecoveryNeeded(item, "Pi could not verify the current session lock");
      return;
    }
    if (relayedWakeAlreadyHandled("", item.events)) {
      forgetRelay(item);
      return;
    }
    const result = spawnSync(armScript, ["--record-relayed-wakes"], {
      cwd: fmRoot,
      encoding: "utf8",
      input: `${relayedEventsPrefix}${JSON.stringify(item.events)}\n`,
      timeout: 3000,
      env: { ...process.env, MX_HOME: fmHome, MX_ROOT_OVERRIDE: fmRoot },
    });
    if (result.status === 0) {
      forgetRelay(item);
    } else {
      relayRecoveryNeeded(item, (result.stderr ?? "").trim() || String(result.error || "delivery receipt unavailable"));
    }
  }

  function submitRelay(item: PendingRelay): void {
    if (stopping) return;
    if (lockOwnership() !== "owned") {
      relayRecoveryNeeded(item, "Pi could not verify the current session lock");
      return;
    }
    const attempt = ++item.attempt;
    item.recoveryNeeded = false;
    item.timer = setTimeout(() => {
      if (relayedWakeAlreadyHandled("", item.events)) {
        forgetRelay(item);
        return;
      }
      // A queued Pi input can legitimately wait for a long active turn.
      let queued = false;
      try { queued = latestContext?.hasPendingMessages?.() === true; } catch {}
      if (queued) {
        // If the queue is later cleared, explicit repair can verify that it
        // is empty and no native message ever recorded this offer.
        item.recoveryNeeded = true;
      } else {
        relayRecoveryNeeded(item, "Pi did not observe the exact input");
      }
    }, armReadyTimeoutMs);
    item.timer.unref();
    try {
      // Pi 1.9 dispatches this API without returning a native receipt.
      // Only message_start or a canonical acknowledgement establishes observation.
      void Promise.resolve(pi.sendUserMessage(item.content, { deliverAs: "followUp" }))
        .catch((error) => {
          if (item.attempt === attempt) relayRecoveryNeeded(item, String(error));
        });
    } catch (error) {
      relayRecoveryNeeded(item, String(error));
    }
  }

  function repairRelay(ctx: ExtensionContext | undefined): ArmResult {
    const item = [...relayed.values()].find((candidate) => candidate.recoveryNeeded);
    if (!item) return startArm();
    if (lockOwnership() !== "owned") return { ok: false, message: "watcher: this Pi session no longer owns the lock" };
    if (relayedWakeAlreadyHandled("", item.events)) {
      forgetRelay(item);
      return startArm();
    }
    const history = ctx?.sessionManager?.getBranch?.();
    const seen = history?.some((entry) => entry.type === "message" && userMessageText(entry.message) === item.content);
    if (item.observing || seen) {
      recordRelayObservation(item);
      if (relayed.has(item.content)) return { ok: false, message: "watcher: Pi observed this wake, but its handoff receipt could not be recorded" };
      return startArm();
    }
    if (!ctx?.isIdle?.() || ctx.hasPendingMessages?.() !== false || !history) {
      return { ok: false, message: "watcher: Pi follow-up remains unobserved. Claim queued wakes or use /mx-watch-arm-pi when Pi is idle and its native input queue is empty." };
    }
    submitRelay(item);
    return { ok: true, message: "watcher: retried the unobserved relayed wake after checking Pi's queue and session history" };
  }

  pi.on?.("message_start", (event) => {
    const text = userMessageText(event.message);
    const item = text && relayed.get(text);
    if (item) recordRelayObservation(item);
  });

  function surfaceFailure(message: string): void {
    retainFailure(message);
    void sendWake(message).catch((error) => {
      const failure = `${message}\nPi follow-up delivery failed: ${String(error)}`;
      retainFailure(failure);
      notifyFailure(failure);
    });
  }

  function retryDelay(attempt: number): number {
    return Math.min(retryMaxMs, retryBaseMs * 2 ** Math.max(0, attempt - 1));
  }

  function waitForRetry(attempt: number): Promise<void> {
    return new Promise((resolveRetry) => {
      const timer = setTimeout(resolveRetry, retryDelay(attempt));
      timer.unref();
    });
  }

  function waitForReadiness(armChild: ChildProcess): Promise<boolean> {
    const readiness = armReadiness.get(armChild);
    if (!readiness) return Promise.resolve(false);
    return new Promise((resolveReady) => {
      const timer = setTimeout(() => resolveReady(false), armReadyTimeoutMs);
      timer.unref();
      void readiness.then((ready) => {
        clearTimeout(timer);
        resolveReady(ready);
      });
    });
  }

  async function retireArm(armChild: ChildProcess | null): Promise<boolean> {
    if (!armChild) return true;
    armChild.kill("SIGTERM");
    const closed = armClose.get(armChild);
    if (!closed) return false;
    return new Promise((resolveRetired) => {
      const timer = setTimeout(() => resolveRetired(false), armRetireTimeoutMs);
      timer.unref();
      void closed.then(() => {
        clearTimeout(timer);
        resolveRetired(true);
      });
    });
  }

  async function restoreAfterActionableClose(predecessorArmPid: string): Promise<string> {
    let failure = "";
    for (let attempt = 0; attempt <= retryLimit; attempt += 1) {
      if (stopping) return "";
      const replacement = startArm(predecessorArmPid);
      const successorChild = child;
      if (replacement.ok && successorChild && await waitForReadiness(successorChild)) return "";
      if (replacement.ok) {
        failure = "watcher: FAILED - Pi extension could not verify a ready successor watcher";
        if (!(await retireArm(successorChild))) {
          return `${failure}\nwatcher: FAILED - Pi extension could not restore watcher continuity because the unready successor arm did not exit within ${armRetireTimeoutMs}ms`;
        }
      } else {
        failure = /(?:read-only|no live session)/.test(replacement.message)
          ? `watcher: FAILED - Pi extension cannot restore continuity because this session no longer owns the lock\n${replacement.message}`
          : `watcher: FAILED - Pi extension could not start the successor watcher cycle\n${replacement.message}`;
        if (/(?:read-only|no live session)/.test(replacement.message)) break;
      }
      if (attempt === retryLimit) break;
      await waitForRetry(attempt + 1);
    }
    return `${failure}\nwatcher: FAILED - Pi extension could not restore watcher continuity after ${retryLimit} retries`;
  }

  function scheduleRetry(message: string, predecessorArmPid: string): void {
    if (stopping || child || retryTimer) return;
    const ownership = lockOwnership();
    if (ownership !== "owned") {
      surfaceFailure(`watcher: FAILED - Pi extension cannot restore continuity because this session no longer owns the lock\n${message}`);
      return;
    }
    retryFailures += 1;
    if (retryFailures > retryLimit) {
      surfaceFailure(`watcher: FAILED - Pi extension could not restore watcher continuity after ${retryLimit} retries\n${message}`);
      return;
    }
    const timer = setTimeout(() => {
      if (retryTimer === timer) retryTimer = null;
      const result = startArm(predecessorArmPid);
      if (!result.ok) {
        surfaceFailure(`watcher: FAILED - Pi extension could not launch a continuity retry\n${result.message}`);
      }
    }, retryDelay(retryFailures));
    timer.unref();
    retryTimer = timer;
  }

  function startArm(predecessorArmPid = ""): ArmResult {
    if (stopping) return { ok: false, message: "watcher: not armed - Pi session is shutting down" };
    const ownership = lockOwnership();
    if (ownership === "other") return { ok: false, message: "watcher: read-only - session lock is held by another orchestrator session" };
    if (ownership === "missing") {
      return {
        ok: false,
        message: "watcher: not armed - no live session holds the lock; run bin/mx-session-start.sh to reclaim it, then call mx_watch_arm_pi to re-arm",
      };
    }
    markLoaded();
    if (child) {
      return {
        ok: true,
        message: `watcher: unchanged - Pi extension already owns an arm child; no manual re-arm needed; ${repairOnlyHint}`,
      };
    }
    if (retryTimer) {
      return {
        ok: true,
        message: `watcher: unchanged - Pi extension already owns a scheduled continuity retry; no manual re-arm needed; ${repairOnlyHint}`,
      };
    }
    const id = ++seq;
    const env = {
      ...process.env,
      MX_HOME: fmHome,
      MX_ROOT_OVERRIDE: fmRoot,
      MX_CONFIG_OVERRIDE: config,
      MX_WATCH_ARM_SCRIPT: armScript,
      MX_WATCH_PREDECESSOR_ARM_PID: predecessorArmPid,
      MX_WATCH_DEFER_RELAYED_RECEIPT: "1",
      MX_WATCH_IN_FLIGHT_RELAYED_EVENTS: JSON.stringify(
        Object.assign({}, ...[...relayed.values()].map((item) => item.events)),
      ),
    };
    const armChild = spawn("bash", ["-lc", "exec \"$MX_WATCH_ARM_SCRIPT\" --restart"], {
      cwd: fmRoot,
      env,
      stdio: ["ignore", "pipe", "pipe"],
    });
    child = armChild;
    let stdout = "";
    let stderr = "";
    let settled = false;
    let readinessSettled = false;
    let resolveReadiness: (ready: boolean) => void = () => {};
    let resolveClosed: () => void = () => {};
    const readiness = new Promise<boolean>((resolveReady) => {
      resolveReadiness = resolveReady;
    });
    armReadiness.set(armChild, readiness);
    const closed = new Promise<void>((resolveClosedChild) => {
      resolveClosed = resolveClosedChild;
    });
    armClose.set(armChild, closed);
    const settleReadiness = (ready: boolean): void => {
      if (readinessSettled) return;
      readinessSettled = true;
      resolveReadiness(ready);
    };
    const observeEstablishedArm = (): void => {
      if (/^watcher: (?:started|attached)\b/m.test(`${stdout}\n${stderr}`)) {
        settleReadiness(true);
        try {
          if (!readFileSync(failureMarker, "utf8").includes("delivery failed")) unlinkSync(failureMarker);
        } catch {}
      }
    };
    const releaseChild = (): void => {
      if (child === armChild) child = null;
    };
    armChild.stdout.on("data", (chunk: Buffer) => {
      stdout += chunk.toString();
      observeEstablishedArm();
    });
    armChild.stderr.on("data", (chunk: Buffer) => {
      stderr += chunk.toString();
      observeEstablishedArm();
    });
    armChild.on("close", (code: number | null, signal: NodeJS.Signals | null) => {
      if (settled) return;
      settled = true;
      resolveClosed();
      const classification = classifyClose(stdout, stderr, code, signal);
      releaseChild();
      if (stopping) {
        settleReadiness(false);
        return;
      }
      const predecessor = String(armChild.pid ?? "");
      if (classification.kind === "actionable") {
        retryFailures = 0;
        const item: PendingRelay | undefined = classification.events
          ? { content: wakeContent(classification.message, classification.events), events: classification.events, attempt: 0, observing: false, recoveryNeeded: false }
          : undefined;
        if (item) relayed.set(item.content, item);
        restoring = true;
        void (async () => {
          const failure = await restoreAfterActionableClose(predecessor);
          restoring = false;
          // A retained wake can close before the first beacon is observed.
          // Complete initial readiness only after the successor is verified.
          settleReadiness(!failure);
          if (stopping) return;
          if (item) {
            if (relayedWakeAlreadyHandled(classification.message, item.events)) {
              forgetRelay(item);
              if (failure) surfaceFailure(failure);
              return;
            }
            if (failure) {
              relayed.delete(item.content);
              item.content = wakeContent(`${classification.message}\n\n${failure}`, item.events);
              relayed.set(item.content, item);
            }
            submitRelay(item);
          } else if (failure || !relayedWakeAlreadyHandled(classification.message)) {
            await sendWake(failure ? `${classification.message}\n\n${failure}` : classification.message);
          }
        })().catch((error) => {
          settleReadiness(false);
          if (item) {
            relayRecoveryNeeded(item, String(error));
          } else {
            const failure = `Pi follow-up delivery failed: ${String(error)}; durable wakes remain unfinished`;
            retainFailure(failure);
            notifyFailure(failure);
          }
        });
        return;
      }
      settleReadiness(false);
      if (restoring) return;
      scheduleRetry(classification.message, predecessor);
    });
    armChild.on("error", (error: Error) => {
      if (settled) return;
      settled = true;
      resolveClosed();
      settleReadiness(false);
      releaseChild();
      if (stopping) return;
      if (restoring) return;
      scheduleRetry(`watcher: FAILED - Pi extension arm child ${id} failed: ${error.message}`, String(armChild.pid ?? ""));
    });
    return {
      ok: true,
      message: `watcher: started Pi extension arm child ${id}; future ordinary re-arms are automatic; ${repairOnlyHint}`,
    };
  }

  // Pi awaits agent_end handlers before agent_settled and its turn-end guard.
  // The native lifecycle, rather than a model tool call, starts the first cycle.
  pi.on?.("agent_end", async (_event, ctx) => {
    adoptContext(ctx);
    for (const item of relayed.values()) {
      if (relayedWakeAlreadyHandled("", item.events)) forgetRelay(item);
    }
    if (automaticStarted || stopping || child || retryTimer || lockOwnership() !== "owned") return;
    const status = spawnSync(statusScript, ["--harness", "pi", "--status"], {
      encoding: "utf8", timeout: 3000, env: process.env,
    });
    let projection: { needed?: boolean; away?: boolean };
    try {
      if (status.status !== 0) throw new Error(status.stderr || "status owner unavailable");
      projection = JSON.parse(status.stdout);
    } catch (error) {
      automaticStarted = true;
      surfaceFailure(`watcher: FAILED - Pi automatic startup could not inspect supervision need: ${String(error)}`);
      return;
    }
    if (!projection.needed || projection.away) return;
    automaticStarted = true;
    const result = startArm();
    const started = child;
    if (!result.ok || !started || !(await waitForReadiness(started))) {
      restoring = true;
      const retired = await retireArm(started);
      restoring = false;
      surfaceFailure(`watcher: FAILED - Pi automatic startup did not establish a ready watcher; ${result.message}${retired ? "" : "; unready child could not retire within the bounded cleanup budget"}`);
    }
  });

  pi.on?.("session_start", (_event, ctx) => {
    adoptContext(ctx);
    markLoaded();
  });
  pi.on?.("session_shutdown", () => {
    stopArm();
    process.off("exit", cleanupOnProcessExit);
  });

  pi.registerCommand?.("mx-watch-arm-pi", {
    description: "Arm orchestrator watcher supervision through the Pi extension instead of foreground bash.",
    handler: async (_args, ctx) => {
      adoptContext(ctx);
      const result = repairRelay(ctx);
      ctx.ui.notify(result.message, result.ok ? "info" : "warning");
    },
  });

  pi.registerTool?.({
    name: "mx_watch_arm_pi",
    label: "Arm orchestrator watcher",
    description: "Repair the first required Pi watcher cycle if native automatic startup fails, or repair one only after a notification says the cycle is missing, failed, or unhealthy. Do not call after ordinary work or ordinary notifications; the Pi extension re-arms automatically. Never run bin/mx-watch-arm.sh through bash.",
    promptSnippet: "Native turn end starts the first cycle automatically. Repair a cycle reported missing, failed, or unhealthy; ordinary re-arming is automatic.",
    promptGuidelines: [
      "Call mx_watch_arm_pi only for the first required cycle after automatic startup fails or after a notification says the cycle is missing, failed, or unhealthy. Do not call it after ordinary work, turn completion, or ordinary signal, stale, check, or heartbeat handling because the Pi extension owns re-arming. Never run bin/mx-watch-arm.sh through bash.",
    ],
    parameters: Type.Object({}),
    renderShell: "self",
    renderCall: (_args, theme, context) => {
      if (calmHides("assistant-tool-call")) return new Container();
      if (calmPresentation.stockExportRendering) {
        return new Text(theme.fg("toolTitle", theme.bold("mx_watch_arm_pi")), 0, 0);
      }
      const state = context.state as WatchToolShellState;
      state.call = new Text(theme.fg("toolTitle", theme.bold("mx_watch_arm_pi")), 0, 0);
      return refreshWatchToolShell(state, theme, context);
    },
    renderResult: (result, _options, theme, context) => {
      if (calmHides("tool-result")) return new Container();
      const output = result.content
        .filter((item) => item.type === "text")
        .map((item) => item.text)
        .join("\n");
      if (calmPresentation.stockExportRendering) {
        return new Text(theme.fg("toolOutput", output), 0, 0);
      }
      const state = context.state as WatchToolShellState;
      state.result = output
        ? new Text(theme.fg("toolOutput", output), 0, 0)
        : new Container();
      refreshWatchToolShell(state, theme, context);
      return new Container();
    },
    execute: async (_callId, _args, _signal, _update, ctx) => {
      const result = repairRelay(ctx);
      return {
        content: [{ type: "text", text: result.message }],
        details: result,
      };
    },
  });

  markLoaded();
}
