#!/usr/bin/env bash
# Tests for the tracked Pi primary watcher extension and Pi daemon wiring.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(mx_test_tmproot mx-pi-watch-extension)
EXT="$ROOT/cli/Runtime/.pi/extensions/mx-primary-pi-watch.ts"
# Node 24 warns when these test-only dynamic imports load tracked ESM plugins
# without an explicit package boundary. The warning is
# unrelated to plugin output, which the assertions intentionally require empty.
export NODE_NO_WARNINGS=1

install_pi_watch_extension_fixture() {
  local repo=$1
  mkdir -p \
    "$repo/.pi/extensions/lib" \
    "$repo/node_modules/@earendil-works/pi-coding-agent" \
    "$repo/node_modules/@earendil-works/pi-tui" \
    "$repo/node_modules/typebox"
  cp "$EXT" "$repo/.pi/extensions/mx-primary-pi-watch.ts"
  cp "$ROOT/cli/Runtime/.pi/extensions/lib/mx-calm-visibility.ts" "$repo/.pi/extensions/lib/mx-calm-visibility.ts"
  cp "$ROOT/cli/Runtime/.pi/extensions/lib/mx-operational-input.ts" "$repo/.pi/extensions/lib/mx-operational-input.ts"
  mkdir -p "$repo/bin"
  cp "$ROOT/bin/mx-operational-input.sh" "$repo/bin/mx-operational-input.sh"
  cp "$ROOT/bin/mx-rust-runtime.sh" "$repo/bin/mx-rust-runtime.sh"
  chmod +x "$repo/bin/mx-operational-input.sh"
  cp "$ROOT/bin/mx-supervision-instructions.sh" "$repo/bin/mx-supervision-instructions.sh"
  chmod +x "$repo/bin/mx-supervision-instructions.sh"
  cat > "$repo/node_modules/@earendil-works/pi-coding-agent/package.json" <<'JSON'
{"name":"@earendil-works/pi-coding-agent","type":"module","exports":"./index.js"}
JSON
  cat > "$repo/node_modules/@earendil-works/pi-coding-agent/index.js" <<'JS'
export function getMarkdownTheme() { return {}; }
export class UserMessageComponent {
  render() { return []; }
  invalidate() {}
}
JS
  cat > "$repo/node_modules/@earendil-works/pi-tui/package.json" <<'JSON'
{"name":"@earendil-works/pi-tui","type":"module","exports":"./index.js"}
JSON
  cat > "$repo/node_modules/@earendil-works/pi-tui/index.js" <<'JS'
export class Box {
  addChild() {}
  clear() {}
  setBgFn() {}
}
export class Container {}
export class Text {}
JS
  cat > "$repo/node_modules/typebox/package.json" <<'JSON'
{"name":"typebox","type":"module","exports":"./index.js"}
JSON
  cat > "$repo/node_modules/typebox/index.js" <<'JS'
export const Type = {
  Object(properties) {
    return { type: "object", properties, additionalProperties: false };
  },
};
JS
}

test_tracked_extension_present_and_self_hashing() {
  local text
  assert_present "$EXT" "tracked Pi primary watcher extension is missing"
  text=$(cat "$EXT")
  assert_contains "$text" "mx_watch_arm_pi" "tracked extension missing tool name"
  assert_contains "$text" "mx-watch-arm-pi" "tracked extension missing command name"
  assert_contains "$text" "mx-watch-arm.sh" "tracked extension missing watcher arm"
  assert_contains "$text" "sendUserMessage" "tracked extension missing Pi wake API"
  assert_contains "$text" 'encodeMultplxOperationalInput' "tracked extension does not construct typed synthetic user-role wakes"
  assert_contains "$text" "deliverAs: \"followUp\"" "tracked extension missing followUp delivery"
  assert_contains "$text" ".pi-watch-extension-loaded" "tracked extension missing loaded marker"
  assert_contains "$text" 'createHash("sha256").update(readFileSync(extensionFile)).digest("hex")' "tracked extension does not self-hash its own content for extensionVersion"
  assert_contains "$text" 'fileURLToPath(import.meta.url)' "tracked extension does not self-locate via import.meta.url"
  assert_contains "$text" 'type LockOwnership = "owned" | "missing" | "other"' "tracked extension does not distinguish missing lock from another owner"
  assert_contains "$text" "readFileSync(\`\${state}/.lock\`" "tracked extension does not read the effective session lock"
  assert_contains "$text" 'return pidAlive(lockPid) ? "other" : "missing"' "tracked extension does not allow a pre-lock load marker"
  assert_contains "$text" 'if (lockOwnership() === "other") return' "tracked extension overwrites another live session marker"
  assert_contains "$text" 'const ownership = lockOwnership()' "tracked extension arm does not inspect the distinct lock ownership state"
  assert_contains "$text" 'if (ownership === "other") return { ok: false' "tracked extension arm does not preserve the live-other read-only refusal"
  assert_contains "$text" 'if (ownership === "missing")' "tracked extension arm collapses a stale or absent lock into the live-other refusal"
  assert_contains "$text" "no live session holds the lock" "tracked extension arm missing stale-lock recovery guidance"
  assert_contains "$text" "run bin/mx-session-start.sh to reclaim it" "tracked extension arm does not direct stale-lock reclamation"
  assert_contains "$text" "call mx_watch_arm_pi to re-arm" "tracked extension arm does not direct supervision re-arm"
  assert_contains "$text" "writeFileSync(marker, \`\${extensionVersion}\\n\${process.pid}\\n\`)" "tracked extension does not write the content version and process marker"
  assert_contains "$text" "const config = process.env.MX_CONFIG_OVERRIDE" "tracked extension missing effective config resolution"
  assert_contains "$text" "MX_CONFIG_OVERRIDE: config" "tracked extension does not pass the effective config to the watcher arm"
  assert_contains "$text" "MX_WATCH_ARM_SCRIPT: armScript" "tracked extension does not pass the effective watcher arm script"
  assert_contains "$text" "exec \\\"\$MX_WATCH_ARM_SCRIPT\\\" --restart" "tracked extension does not restart into a Pi-owned watcher child"
  assert_contains "$text" 'label: "Arm orchestrator watcher"' "tracked extension tool is missing its human-readable label"
  assert_not_contains "$text" "Always use this tool" "tracked extension kept broad tool-selection guidance"
  assert_contains "$text" "only for the first required cycle after automatic startup fails or after a notification says the cycle is missing, failed, or unhealthy" "tracked extension tool metadata is missing the Pi first-cycle or explicit-repair rule"
  assert_contains "$text" "Do not call it after ordinary work, turn completion, or ordinary signal, stale, check, or heartbeat handling" "tracked extension prompt guidance does not prevent redundant ordinary-notification calls"
  assert_contains "$text" 'parameters: Type.Object({})' "tracked extension tool is not using Pi's canonical TypeBox schema"
  assert_contains "$text" 'content: [{ type: "text", text: result.message }]' "tracked extension tool is missing Pi text content"
  assert_contains "$text" 'details: result' "tracked extension tool is missing structured result details"
  assert_contains "$text" 'ctx.ui.notify' "tracked extension command does not notify through Pi's UI"
  assert_contains "$text" 'process.once("exit", cleanupOnProcessExit)' "tracked extension lacks clean-process-exit cleanup"
  pass "Pi primary watcher extension is tracked, self-hashing, and self-locating"
}

test_spawn_template_mentions_pi_watch_placeholder() {
  local text
  text=$(cat "$ROOT/crates/multplx-cli/src/lib.rs")
  assert_contains "$text" '.join(".pi/extensions/mx-primary-turnend-guard.ts")' \
    "native Pi daemon launch does not include the primary turn-end extension"
  assert_contains "$text" '.join(".pi/extensions/mx-primary-pi-watch.ts")' \
    "native Pi daemon launch does not include the primary watcher extension"
  assert_not_contains "$text" "mx-pi-watch-extension.sh" \
    "native mx-spawn should not generate the Pi watch extension before launch"
  pass "Pi daemon launch wiring includes both tracked primary extensions"
}

test_pi_extension_reports_external_healthy_watcher() {
  local repo home plugin out status
  repo="$TMP_ROOT/pi-external-healthy-root"
  home="$TMP_ROOT/pi-external-healthy-home"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_pi_watch_extension_fixture "$repo"
  plugin="$repo/.pi/extensions/mx-primary-pi-watch.ts"
  cat > "$repo/bin/mx-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'watcher: healthy pid=1 (beacon 0s)\n'
SH
  chmod +x "$repo/bin/mx-watch-arm.sh"
  out=$(PLUGIN="$plugin" MX_HOME="$home" MX_ROOT_OVERRIDE="$repo" MX_WATCH_REARM_RETRY_BASE_MS=5 MX_WATCH_REARM_RETRY_MAX_MS=10 MX_WATCH_REARM_RETRY_LIMIT=2 node --input-type=module 2>&1 <<'EOF'
import { writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let handler = null;
let notification = "";
let prompt = "";
const pi = {
  on() {},
  registerCommand(name, options) {
    if (name === "mx-watch-arm-pi") handler = options.handler;
  },
  registerTool() {},
  sendUserMessage: async (message) => {
    prompt = message;
  },
};
writeFileSync(`${process.env.MX_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
if (!handler) {
  console.error("Pi watch command was not registered");
  process.exit(1);
}
const result = await handler("", {
  ui: {
    notify(message) {
      notification = message;
    },
  },
});
if (result !== undefined) {
  console.error(`Pi command returned a value: ${String(result)}`);
  process.exit(1);
}
if (!notification.includes("started Pi extension arm child")) {
  console.error(notification);
  process.exit(1);
}
for (let i = 0; i < 250 && !prompt; i += 1) {
  await new Promise((resolve) => setTimeout(resolve, 20));
}
if (!prompt.startsWith("\u2063MULTPLX_OP: v1 watcher: ")) {
  console.error(`untyped operational follow-up: ${prompt}`);
  process.exit(1);
}
if (!prompt.includes("MULTPLX WATCHER WAKE")) {
  console.error(`missing follow-up prompt: ${prompt}`);
  process.exit(1);
}
if (!prompt.includes("external healthy watcher")) {
  console.error(prompt);
  process.exit(1);
}
if (!prompt.includes("watcher: healthy pid=1")) {
  console.error(prompt);
  process.exit(1);
}
EOF
)
  status=$?
  expect_code 0 "$status" "Pi extension must surface an external healthy watcher as an owned-wake failure"
  [ -z "$out" ] || fail "Pi external-healthy test printed output: $out"
  pass "Pi extension reports external healthy watcher output"
}

test_pi_tool_returns_agent_tool_result() {
  local repo home plugin out status
  repo="$TMP_ROOT/pi-tool-result-root"
  home="$TMP_ROOT/pi-tool-result-home"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_pi_watch_extension_fixture "$repo"
  plugin="$repo/.pi/extensions/mx-primary-pi-watch.ts"
  cat > "$repo/bin/mx-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$repo/bin/mx-watch-arm.sh"
  out=$(PLUGIN="$plugin" MX_HOME="$home" MX_ROOT_OVERRIDE="$repo" node --input-type=module 2>&1 <<'EOF'
import { writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "mx_watch_arm_pi") tool = candidate;
  },
  sendUserMessage: async () => {},
};
writeFileSync(`${process.env.MX_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
if (!tool) throw new Error("Pi watch tool was not registered");
if (tool.label !== "Arm orchestrator watcher") throw new Error(`unexpected label: ${tool.label}`);
if (tool.parameters?.type !== "object") throw new Error("tool parameters are not a TypeBox object schema");
const metadata = [tool.description, tool.promptSnippet, ...(tool.promptGuidelines ?? [])].join("\n");
if (metadata.includes("Always use this tool")) throw new Error(`broad tool-selection metadata remained visible: ${metadata}`);
if (!tool.description.includes("first required Pi watcher cycle")) throw new Error(`tool description omitted the first-cycle condition: ${tool.description}`);
if (!tool.promptSnippet.includes("ordinary re-arming is automatic")) throw new Error(`tool snippet omitted automatic continuation: ${tool.promptSnippet}`);
if (!tool.promptGuidelines.some((guideline) => guideline.includes("ordinary signal, stale, check, or heartbeat handling"))) {
  throw new Error(`tool guidelines omitted ordinary-notification prevention: ${tool.promptGuidelines}`);
}
const result = await tool.execute("tool-call-1", {}, undefined, undefined, {});
if (!Array.isArray(result.content) || result.content[0]?.type !== "text") {
  throw new Error(`invalid tool content: ${JSON.stringify(result)}`);
}
if (!result.content[0].text.includes("started Pi extension arm child")) {
  throw new Error(`unexpected tool text: ${result.content[0].text}`);
}
if (!result.content[0].text.includes("future ordinary re-arms are automatic")) {
  throw new Error(`initial tool result omitted automatic continuation guidance: ${result.content[0].text}`);
}
if (!result.content[0].text.includes("only after a later notification says the cycle is missing, failed, or unhealthy")) {
  throw new Error(`initial tool result omitted the repair-only condition: ${result.content[0].text}`);
}
if (result.details?.ok !== true || result.details?.message !== result.content[0].text) {
  throw new Error(`invalid tool details: ${JSON.stringify(result.details)}`);
}
EOF
)
  status=$?
  expect_code 0 "$status" "Pi custom tool must expose first-cycle or repair-only metadata and return Pi's AgentToolResult shape"
  [ -z "$out" ] || fail "Pi tool-result test printed output: $out"
  pass "Pi custom tool exposes repair-only metadata and returns automatic-continuation guidance"
}

test_pi_redundant_tool_call_is_owned_noop() {
  local repo home plugin log stop out status
  repo="$TMP_ROOT/pi-redundant-tool-root"
  home="$TMP_ROOT/pi-redundant-tool-home"
  log="$TMP_ROOT/pi-redundant-tool.log"
  stop="$TMP_ROOT/pi-redundant-tool.stop"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_pi_watch_extension_fixture "$repo"
  plugin="$repo/.pi/extensions/mx-primary-pi-watch.ts"
  cat > "$repo/bin/mx-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'arm\n' >> "${MX_ARM_LOG:?}"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
while [ ! -e "$MX_STOP_FILE" ]; do sleep 0.02; done
SH
  chmod +x "$repo/bin/mx-watch-arm.sh"
  out=$(PLUGIN="$plugin" MX_HOME="$home" MX_ROOT_OVERRIDE="$repo" MX_ARM_LOG="$log" MX_STOP_FILE="$stop" node --input-type=module 2>&1 <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "mx_watch_arm_pi") tool = candidate;
  },
  sendUserMessage: async () => {},
};
writeFileSync(`${process.env.MX_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
const initial = await tool.execute("tool-call-first", {}, undefined, undefined, {});
if (!initial.content[0]?.text.includes("started Pi extension arm child")) {
  throw new Error(`initial call did not start the arm child: ${initial.content[0]?.text}`);
}
const redundant = await tool.execute("tool-call-redundant", {}, undefined, undefined, {});
if (!redundant.content[0]?.text.includes("Pi extension already owns an arm child; no manual re-arm needed")) {
  throw new Error(`redundant call omitted ownership-based no-op guidance: ${redundant.content[0]?.text}`);
}
if (/^watcher: healthy\b/.test(redundant.content[0]?.text)) {
  throw new Error(`redundant call overclaimed independent health: ${redundant.content[0]?.text}`);
}
if (!redundant.content[0]?.text.includes("only after a later notification says the cycle is missing, failed, or unhealthy")) {
  throw new Error(`redundant call omitted the repair-only condition: ${redundant.content[0]?.text}`);
}
for (let i = 0; i < 100 && !existsSync(process.env.MX_ARM_LOG); i += 1) {
  await new Promise((resolve) => setTimeout(resolve, 10));
}
if (!existsSync(process.env.MX_ARM_LOG)) throw new Error("initial arm child did not start");
await new Promise((resolve) => setTimeout(resolve, 100));
const rows = readFileSync(process.env.MX_ARM_LOG, "utf8").trim().split("\n");
if (rows.length !== 1) throw new Error(`redundant call spawned ${rows.length} arm children`);
writeFileSync(process.env.MX_STOP_FILE, "stop\n");
EOF
)
  status=$?
  expect_code 0 "$status" "Pi redundant tool call must remain an ownership-based no-op with repair-only guidance"
  [ -z "$out" ] || fail "Pi redundant-call test printed output: $out"
  pass "Pi redundant tool call returns ownership guidance and spawns no second child"
}

test_pi_scheduled_retry_call_is_owned_noop() {
  local repo home plugin log out status
  repo="$TMP_ROOT/pi-scheduled-retry-root"
  home="$TMP_ROOT/pi-scheduled-retry-home"
  log="$TMP_ROOT/pi-scheduled-retry.log"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_pi_watch_extension_fixture "$repo"
  plugin="$repo/.pi/extensions/mx-primary-pi-watch.ts"
  cat > "$repo/bin/mx-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'arm\n' >> "${MX_ARM_LOG:?}"
exit 0
SH
  chmod +x "$repo/bin/mx-watch-arm.sh"
  out=$(PLUGIN="$plugin" MX_HOME="$home" MX_ROOT_OVERRIDE="$repo" MX_ARM_LOG="$log" MX_WATCH_REARM_RETRY_BASE_MS=10000 MX_WATCH_REARM_RETRY_MAX_MS=10000 node --input-type=module 2>&1 <<'EOF'
import { readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "mx_watch_arm_pi") tool = candidate;
  },
  sendUserMessage: async () => {},
};
writeFileSync(`${process.env.MX_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
await tool.execute("tool-call-first", {}, undefined, undefined, {});
let redundant = null;
for (let i = 0; i < 100; i += 1) {
  await new Promise((resolve) => setTimeout(resolve, 10));
  redundant = await tool.execute("tool-call-during-retry", {}, undefined, undefined, {});
  if (redundant.content[0]?.text.includes("scheduled continuity retry")) break;
}
if (!redundant?.content[0]?.text.includes("Pi extension already owns a scheduled continuity retry; no manual re-arm needed")) {
  throw new Error(`scheduled retry did not return ownership-based no-op guidance: ${redundant?.content[0]?.text}`);
}
if (/^watcher: healthy\b/.test(redundant.content[0]?.text)) {
  throw new Error(`scheduled retry call overclaimed independent health: ${redundant.content[0]?.text}`);
}
if (!redundant.content[0]?.text.includes("only after a later notification says the cycle is missing, failed, or unhealthy")) {
  throw new Error(`scheduled retry call omitted the repair-only condition: ${redundant.content[0]?.text}`);
}
await new Promise((resolve) => setTimeout(resolve, 100));
const rows = readFileSync(process.env.MX_ARM_LOG, "utf8").trim().split("\n");
if (rows.length !== 1) throw new Error(`scheduled retry call spawned ${rows.length} arm children`);
EOF
)
  status=$?
  expect_code 0 "$status" "Pi scheduled-retry call must not duplicate the extension-owned retry"
  [ -z "$out" ] || fail "Pi scheduled-retry test printed output: $out"
  pass "Pi scheduled retry remains extension-owned after another tool call"
}

test_pi_actionable_close_starts_single_successor_before_delivery() {
  local repo home plugin log stop out status
  repo="$TMP_ROOT/pi-continuous-rearm-root"
  home="$TMP_ROOT/pi-continuous-rearm-home"
  log="$TMP_ROOT/pi-continuous-rearm.log"
  stop="$TMP_ROOT/pi-continuous-rearm.stop"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_pi_watch_extension_fixture "$repo"
  plugin="$repo/.pi/extensions/mx-primary-pi-watch.ts"
  cat > "$repo/bin/mx-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'arm=%s predecessor=%s\n' "$$" "${MX_WATCH_PREDECESSOR_ARM_PID:-none}" >> "${MX_ARM_LOG:?}"
count=$(wc -l < "$MX_ARM_LOG" | tr -d '[:space:]')
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
if [ "$count" -eq 1 ]; then
  printf 'signal: synthetic actionable close\n'
  exit 0
fi
trap 'exit 0' TERM INT
while [ ! -e "$MX_STOP_FILE" ]; do sleep 0.02; done
SH
  chmod +x "$repo/bin/mx-watch-arm.sh"
  out=$(PLUGIN="$plugin" MX_HOME="$home" MX_ROOT_OVERRIDE="$repo" MX_ARM_LOG="$log" MX_STOP_FILE="$stop" node --input-type=module 2>&1 <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
let deliveryStarted = false;
let rowsAtDelivery = 0;
let releaseDelivery = () => {};
const deliveryBlocked = new Promise((resolve) => {
  releaseDelivery = resolve;
});
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "mx_watch_arm_pi") tool = candidate;
  },
  sendUserMessage: async () => {
    rowsAtDelivery = existsSync(process.env.MX_ARM_LOG)
      ? readFileSync(process.env.MX_ARM_LOG, "utf8").trim().split("\n").length
      : 0;
    deliveryStarted = true;
    await deliveryBlocked;
  },
};
writeFileSync(`${process.env.MX_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
await tool.execute("tool-call-continuity", {}, undefined, undefined, {});
for (let i = 0; i < 250; i += 1) {
  const rows = existsSync(process.env.MX_ARM_LOG)
    ? readFileSync(process.env.MX_ARM_LOG, "utf8").trim().split("\n")
    : [];
  if (rows.length >= 2 && deliveryStarted) break;
  await new Promise((resolve) => setTimeout(resolve, 10));
}
const rows = readFileSync(process.env.MX_ARM_LOG, "utf8").trim().split("\n");
if (rows.length !== 2) throw new Error(`expected one successor arm, got ${rows.length}: ${rows.join(" | ")}`);
if (!deliveryStarted) throw new Error("wake delivery did not begin");
if (rowsAtDelivery !== 2) throw new Error(`wake delivery began before successor establishment (${rowsAtDelivery} arm rows)`);
if (!/predecessor=[0-9]+/.test(rows[1])) throw new Error(`successor did not receive predecessor identity: ${rows[1]}`);
await new Promise((resolve) => setTimeout(resolve, 100));
const stableRows = readFileSync(process.env.MX_ARM_LOG, "utf8").trim().split("\n");
if (stableRows.length !== 2) throw new Error(`single-flight violation launched ${stableRows.length} arms`);
writeFileSync(process.env.MX_STOP_FILE, "stop\n");
releaseDelivery();
process.exit(0);
EOF
  )
  status=$?
  expect_code 0 "$status" "Pi actionable close must start one successor before wake delivery settles"
  [ -z "$out" ] || fail "Pi continuous-rearm test printed output: $out"
  pass "Pi actionable close starts one successor before wake delivery settles"
}

test_pi_hung_successor_falls_back_to_typed_wake() {
  local repo home plugin log out status
  repo="$TMP_ROOT/pi-hung-successor-root"
  home="$TMP_ROOT/pi-hung-successor-home"
  log="$TMP_ROOT/pi-hung-successor.log"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_pi_watch_extension_fixture "$repo"
  plugin="$repo/.pi/extensions/mx-primary-pi-watch.ts"
  cat > "$repo/bin/mx-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'arm=%s\n' "$$" >> "${MX_ARM_LOG:?}"
count=$(wc -l < "$MX_ARM_LOG" | tr -d '[:space:]')
if [ "$count" -eq 1 ]; then
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
  printf 'signal: synthetic wake\n'
  exit 0
fi
trap 'exit 0' TERM INT
while :; do sleep 0.02; done
SH
  chmod +x "$repo/bin/mx-watch-arm.sh"
  out=$(PLUGIN="$plugin" MX_HOME="$home" MX_ROOT_OVERRIDE="$repo" MX_ARM_LOG="$log" MX_PI_ARM_READY_TIMEOUT_MS=250 MX_WATCH_REARM_RETRY_BASE_MS=5 MX_WATCH_REARM_RETRY_MAX_MS=10 MX_WATCH_REARM_RETRY_LIMIT=2 node --input-type=module 2>&1 <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
let prompt = "";
let rowsAtPrompt = 0;
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "mx_watch_arm_pi") tool = candidate;
  },
  sendUserMessage: async (message) => {
    prompt += message;
    rowsAtPrompt = existsSync(process.env.MX_ARM_LOG)
      ? readFileSync(process.env.MX_ARM_LOG, "utf8").trim().split("\n").length
      : 0;
  },
};
writeFileSync(`${process.env.MX_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
await tool.execute("tool-call-hung-successor", {}, undefined, undefined, {});
for (let i = 0; i < 500 && !prompt; i += 1) {
  await new Promise((resolve) => setTimeout(resolve, 10));
}
const rows = existsSync(process.env.MX_ARM_LOG)
  ? readFileSync(process.env.MX_ARM_LOG, "utf8").trim().split("\n")
  : [];
if (rows.length !== 4) throw new Error(`expected one successor plus two retries, got ${rows.length}: ${rows.join(" | ")}`);
if (rowsAtPrompt !== 4) throw new Error(`wake arrived before restoration exhausted (${rowsAtPrompt} arm rows)`);
if (!prompt.includes("signal: synthetic wake")) throw new Error(`original wake was lost: ${prompt}`);
if (!prompt.includes("could not restore watcher continuity after 2 retries")) throw new Error(`missing typed restoration failure: ${prompt}`);
await new Promise((resolve) => setTimeout(resolve, 100));
const stableRows = readFileSync(process.env.MX_ARM_LOG, "utf8").trim().split("\n");
if (stableRows.length !== 4) throw new Error(`single-flight recovery launched ${stableRows.length} arms`);
EOF
)
  status=$?
  expect_code 0 "$status" "Pi must deliver the actionable wake after bounded hung-successor recovery"
  [ -z "$out" ] || fail "Pi hung-successor test printed output: $out"
  pass "Pi hung successor falls back to one typed actionable wake"
}

test_pi_unretired_successor_falls_back_without_retry() {
  local repo home plugin log release out status
  repo="$TMP_ROOT/pi-unretired-successor-root"
  home="$TMP_ROOT/pi-unretired-successor-home"
  log="$TMP_ROOT/pi-unretired-successor.log"
  release="$TMP_ROOT/pi-unretired-successor.release"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_pi_watch_extension_fixture "$repo"
  plugin="$repo/.pi/extensions/mx-primary-pi-watch.ts"
  cat > "$repo/bin/mx-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ -f "$MX_ARM_LOG" ]; then
  count=$(wc -l < "$MX_ARM_LOG" | tr -d '[:space:]')
else
  count=0
fi
if [ "$count" -eq 0 ]; then
  printf 'arm=%s\n' "$$" >> "${MX_ARM_LOG:?}"
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
  printf 'signal: synthetic wake\n'
  exit 0
fi
trap '' TERM INT
printf 'arm=%s\n' "$$" >> "${MX_ARM_LOG:?}"
while [ ! -e "$MX_RELEASE_FILE" ]; do sleep 0.1; done
SH
  chmod +x "$repo/bin/mx-watch-arm.sh"
  out=$(PLUGIN="$plugin" MX_HOME="$home" MX_ROOT_OVERRIDE="$repo" MX_ARM_LOG="$log" MX_RELEASE_FILE="$release" MX_PI_ARM_READY_TIMEOUT_MS=250 MX_WATCH_ARM_RETIRE_TIMEOUT_MS=20 MX_WATCH_REARM_RETRY_BASE_MS=5 MX_WATCH_REARM_RETRY_MAX_MS=10 MX_WATCH_REARM_RETRY_LIMIT=2 node --input-type=module 2>&1 <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
let prompt = "";
let rowsAtPrompt = 0;
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "mx_watch_arm_pi") tool = candidate;
  },
  sendUserMessage: async (message) => {
    prompt += message;
    rowsAtPrompt = existsSync(process.env.MX_ARM_LOG)
      ? readFileSync(process.env.MX_ARM_LOG, "utf8").trim().split("\n").length
      : 0;
  },
};
writeFileSync(`${process.env.MX_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
await tool.execute("tool-call-unretired-successor", {}, undefined, undefined, {});
for (let i = 0; i < 500 && !prompt; i += 1) {
  await new Promise((resolve) => setTimeout(resolve, 10));
}
const rows = existsSync(process.env.MX_ARM_LOG)
  ? readFileSync(process.env.MX_ARM_LOG, "utf8").trim().split("\n")
  : [];
if (rows.length !== 2) throw new Error(`unretired arm overlapped a retry: ${rows.join(" | ")}`);
if (rowsAtPrompt !== 2) throw new Error(`wake arrived after an overlapping retry (${rowsAtPrompt} arm rows)`);
if (!prompt.includes("signal: synthetic wake")) throw new Error(`original wake was lost: ${prompt}`);
if (!prompt.includes("unready successor arm did not exit within 20ms")) throw new Error(`missing unretired-arm failure: ${prompt}`);
writeFileSync(process.env.MX_RELEASE_FILE, "release\n");
await new Promise((resolve) => setTimeout(resolve, 80));
EOF
)
  status=$?
  expect_code 0 "$status" "Pi must fall back without overlapping an unretired successor"
  [ -z "$out" ] || fail "Pi unretired-successor test printed output: $out"
  pass "Pi unretired successor falls back without an overlapping retry"
}

test_pi_late_unretired_close_resumes_supervision() {
  local kind repo home plugin log ready retired release stop out status
  for kind in actionable non-actionable; do
    repo="$TMP_ROOT/pi-late-$kind-root"
    home="$TMP_ROOT/pi-late-$kind-home"
    log="$TMP_ROOT/pi-late-$kind.log"
    ready="$TMP_ROOT/pi-late-$kind.ready"
    retired="$TMP_ROOT/pi-late-$kind.retired"
    release="$TMP_ROOT/pi-late-$kind.release"
    stop="$TMP_ROOT/pi-late-$kind.stop"
    mkdir -p "$repo/bin" "$home/state" "$home/config"
    install_pi_watch_extension_fixture "$repo"
    plugin="$repo/.pi/extensions/mx-primary-pi-watch.ts"
    cat > "$repo/bin/mx-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'arm=%s\n' "$$" >> "${MX_ARM_LOG:?}"
count=$(wc -l < "$MX_ARM_LOG" | tr -d '[:space:]')
if [ "$count" -eq 1 ]; then
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
  printf 'signal: original wake\n'
  exit 0
fi
if [ "$count" -eq 2 ]; then
  trap 'printf "retired\\n" > "${MX_UNRETIRED_RETIRE_FILE:?}"' TERM INT
  printf 'ready\n' > "${MX_UNRETIRED_READY_FILE:?}"
  while [ ! -e "$MX_RELEASE_FILE" ]; do sleep 0.02; done
  [ "$MX_LATE_KIND" = actionable ] && printf 'signal: late wake\n'
  exit 0
fi
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
while [ ! -e "$MX_STOP_FILE" ]; do sleep 0.02; done
SH
    chmod +x "$repo/bin/mx-watch-arm.sh"
    out=$(PLUGIN="$plugin" MX_HOME="$home" MX_ROOT_OVERRIDE="$repo" MX_ARM_LOG="$log" MX_UNRETIRED_READY_FILE="$ready" MX_UNRETIRED_RETIRE_FILE="$retired" MX_RELEASE_FILE="$release" MX_STOP_FILE="$stop" MX_LATE_KIND="$kind" MX_PI_ARM_READY_TIMEOUT_MS=250 MX_WATCH_ARM_RETIRE_TIMEOUT_MS=20 MX_WATCH_REARM_RETRY_BASE_MS=5 MX_WATCH_REARM_RETRY_MAX_MS=10 MX_WATCH_REARM_RETRY_LIMIT=2 node --input-type=module 2>&1 <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const prompts = [];
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "mx_watch_arm_pi") tool = candidate;
  },
  sendUserMessage: async (message) => {
    prompts.push(message);
  },
};
const rows = () => existsSync(process.env.MX_ARM_LOG)
  ? readFileSync(process.env.MX_ARM_LOG, "utf8").trim().split("\n")
  : [];
async function waitFor(predicate, message) {
  for (let i = 0; i < 500; i += 1) {
    if (predicate()) return;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error(message);
}
writeFileSync(`${process.env.MX_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
await tool.execute("tool-call-late-close", {}, undefined, undefined, {});
await waitFor(
  () => existsSync(process.env.MX_UNRETIRED_READY_FILE),
  "unretired successor did not enter its retirement wait",
);
await waitFor(() => prompts.length >= 1, "original fallback was not delivered");
await waitFor(
  () => existsSync(process.env.MX_UNRETIRED_RETIRE_FILE),
  "unretired successor was not asked to retire before fallback",
);
if (rows().length !== 2) throw new Error(`unretired arm overlapped before fallback: ${rows().join(" | ")}`);
if (!prompts[0]?.includes("original wake")) throw new Error(`missing original fallback: ${prompts.join(" | ")}`);
writeFileSync(process.env.MX_RELEASE_FILE, "release\n");
for (let i = 0; i < 500; i += 1) {
  if (rows().length >= 3 && (process.env.MX_LATE_KIND !== "actionable" || prompts.some((message) => message.includes("late wake")))) break;
  await new Promise((resolve) => setTimeout(resolve, 10));
}
if (rows().length !== 3) throw new Error(`late close did not restore one successor: ${rows().join(" | ")}`);
if (process.env.MX_LATE_KIND === "actionable") {
  if (prompts.length !== 2 || !prompts[1].includes("late wake")) throw new Error(`late actionable close was not delivered: ${prompts.join(" | ")}`);
} else if (prompts.length !== 1) {
  throw new Error(`late non-actionable close sent an extra wake: ${prompts.join(" | ")}`);
}
writeFileSync(process.env.MX_STOP_FILE, "stop\n");
await new Promise((resolve) => setTimeout(resolve, 80));
EOF
)
    status=$?
    expect_code 0 "$status" "Pi late $kind close must remain supervised after fallback"
    [ -z "$out" ] || fail "Pi late-$kind test printed output: $out"
  done
  pass "Pi late unretired closes resume classified supervision"
}

test_pi_empty_close_retries_instead_of_disappearing() {
  local repo home plugin log stop out status
  repo="$TMP_ROOT/pi-empty-close-root"
  home="$TMP_ROOT/pi-empty-close-home"
  log="$TMP_ROOT/pi-empty-close.log"
  stop="$TMP_ROOT/pi-empty-close.stop"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_pi_watch_extension_fixture "$repo"
  plugin="$repo/.pi/extensions/mx-primary-pi-watch.ts"
  cat > "$repo/bin/mx-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'arm=%s\n' "$$" >> "${MX_ARM_LOG:?}"
count=$(wc -l < "$MX_ARM_LOG" | tr -d '[:space:]')
if [ "$count" -eq 1 ]; then exit 0; fi
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
while [ ! -e "$MX_STOP_FILE" ]; do sleep 0.02; done
SH
  chmod +x "$repo/bin/mx-watch-arm.sh"
  out=$(PLUGIN="$plugin" MX_HOME="$home" MX_ROOT_OVERRIDE="$repo" MX_ARM_LOG="$log" MX_STOP_FILE="$stop" MX_WATCH_REARM_RETRY_BASE_MS=5 MX_WATCH_REARM_RETRY_MAX_MS=10 MX_WATCH_REARM_RETRY_LIMIT=2 node --input-type=module 2>&1 <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
let prompts = 0;
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "mx_watch_arm_pi") tool = candidate;
  },
  sendUserMessage: async () => {
    prompts += 1;
  },
};
writeFileSync(`${process.env.MX_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
await tool.execute("tool-call-empty", {}, undefined, undefined, {});
for (let i = 0; i < 250; i += 1) {
  const rows = existsSync(process.env.MX_ARM_LOG)
    ? readFileSync(process.env.MX_ARM_LOG, "utf8").trim().split("\n")
    : [];
  if (rows.length >= 2) break;
  await new Promise((resolve) => setTimeout(resolve, 10));
}
const rows = readFileSync(process.env.MX_ARM_LOG, "utf8").trim().split("\n");
if (rows.length !== 2) throw new Error(`clean empty close was ignored: ${rows.join(" | ")}`);
if (prompts !== 0) throw new Error(`restored transient close surfaced ${prompts} failure prompts`);
writeFileSync(process.env.MX_STOP_FILE, "stop\n");
process.exit(0);
EOF
  )
  status=$?
  expect_code 0 "$status" "Pi clean empty close must trigger a bounded continuity retry"
  [ -z "$out" ] || fail "Pi empty-close retry test printed output: $out"
  pass "Pi clean empty close triggers a bounded continuity retry"
}

test_pi_established_empty_close_honors_retry_limit() {
  local repo home plugin log out status
  repo="$TMP_ROOT/pi-established-empty-close-root"
  home="$TMP_ROOT/pi-established-empty-close-home"
  log="$TMP_ROOT/pi-established-empty-close.log"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_pi_watch_extension_fixture "$repo"
  plugin="$repo/.pi/extensions/mx-primary-pi-watch.ts"
  cat > "$repo/bin/mx-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'arm=%s\n' "$$" >> "${MX_ARM_LOG:?}"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
exit 0
SH
  chmod +x "$repo/bin/mx-watch-arm.sh"
  out=$(PLUGIN="$plugin" MX_HOME="$home" MX_ROOT_OVERRIDE="$repo" MX_ARM_LOG="$log" MX_WATCH_REARM_RETRY_BASE_MS=5 MX_WATCH_REARM_RETRY_MAX_MS=10 MX_WATCH_REARM_RETRY_LIMIT=2 node --input-type=module 2>&1 <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
let prompt = "";
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "mx_watch_arm_pi") tool = candidate;
  },
  sendUserMessage: async (message) => {
    prompt += message;
  },
};
writeFileSync(`${process.env.MX_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
await tool.execute("tool-call-established-empty", {}, undefined, undefined, {});
for (let i = 0; i < 250 && !prompt; i += 1) {
  await new Promise((resolve) => setTimeout(resolve, 10));
}
const rows = existsSync(process.env.MX_ARM_LOG)
  ? readFileSync(process.env.MX_ARM_LOG, "utf8").trim().split("\n")
  : [];
if (rows.length !== 3) throw new Error(`retry limit launched ${rows.length} arm cycles: ${rows.join(" | ")}`);
if (!prompt.includes("after 2 retries")) throw new Error(`retry exhaustion was not surfaced: ${prompt}`);
EOF
)
  status=$?
  expect_code 0 "$status" "Pi established clean closes must honor the continuity retry limit"
  [ -z "$out" ] || fail "Pi established-empty-close retry test printed output: $out"
  pass "Pi established clean closes stop at the configured retry limit"
}

test_pi_actionable_close_rechecks_session_lock() {
  local repo home plugin log release out status
  repo="$TMP_ROOT/pi-close-lock-root"
  home="$TMP_ROOT/pi-close-lock-home"
  log="$TMP_ROOT/pi-close-lock.log"
  release="$TMP_ROOT/pi-close-lock.release"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_pi_watch_extension_fixture "$repo"
  plugin="$repo/.pi/extensions/mx-primary-pi-watch.ts"
  cat > "$repo/bin/mx-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'arm=%s\n' "$$" >> "${MX_ARM_LOG:?}"
while [ ! -e "$MX_RELEASE_FILE" ]; do sleep 0.02; done
printf 'signal: lock handoff\n'
SH
  chmod +x "$repo/bin/mx-watch-arm.sh"
  out=$(PLUGIN="$plugin" MX_HOME="$home" MX_ROOT_OVERRIDE="$repo" MX_ARM_LOG="$log" MX_RELEASE_FILE="$release" node --input-type=module 2>&1 <<'EOF'
import { spawn } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
let prompt = "";
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "mx_watch_arm_pi") tool = candidate;
  },
  sendUserMessage: async (message) => {
    prompt += message;
  },
};
const lock = `${process.env.MX_HOME}/state/.lock`;
writeFileSync(lock, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
await tool.execute("tool-call-lock-close", {}, undefined, undefined, {});
const other = spawn(process.execPath, ["-e", "setInterval(() => {}, 1000)"], { stdio: "ignore" });
try {
  writeFileSync(lock, `${other.pid}\n`);
  writeFileSync(process.env.MX_RELEASE_FILE, "release\n");
  for (let i = 0; i < 250 && !prompt.includes("no longer owns the lock"); i += 1) {
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  const rows = readFileSync(process.env.MX_ARM_LOG, "utf8").trim().split("\n");
  if (rows.length !== 1) throw new Error(`successor launched after lock loss: ${rows.join(" | ")}`);
  if (!prompt.includes("no longer owns the lock")) throw new Error(`missing lock-loss failure: ${prompt}`);
} finally {
  other.kill("SIGTERM");
}
EOF
  )
  status=$?
  [ "$status" -eq 0 ] || fail "Pi close handler must verify session-lock ownership before successor launch: $out"
  [ -z "$out" ] || fail "Pi close lock test printed output: $out"
  pass "Pi close handler verifies session-lock ownership before successor launch"
}

test_pi_arm_distinguishes_session_lock_ownership() {
  local repo home plugin log out status
  repo="$TMP_ROOT/pi-lock-ownership-root"
  home="$TMP_ROOT/pi-lock-ownership-home"
  log="$TMP_ROOT/pi-lock-ownership.log"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_pi_watch_extension_fixture "$repo"
  plugin="$repo/.pi/extensions/mx-primary-pi-watch.ts"
  cat > "$repo/bin/mx-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'arm\n' >> "${MX_ARM_LOG:?}"
SH
  chmod +x "$repo/bin/mx-watch-arm.sh"
  out=$(PLUGIN="$plugin" MX_HOME="$home" MX_ROOT_OVERRIDE="$repo" MX_ARM_LOG="$log" node --input-type=module 2>&1 <<'EOF'
import { existsSync, unlinkSync, writeFileSync } from "node:fs";
import { spawn } from "node:child_process";
import { pathToFileURL } from "node:url";

let tool = null;
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "mx_watch_arm_pi") tool = candidate;
  },
  sendUserMessage: async () => {},
};
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
if (!tool) throw new Error("Pi watch tool was not registered");

const lock = `${process.env.MX_HOME}/state/.lock`;
const callArm = () => tool.execute("tool-call-lock", {}, undefined, undefined, {});
const assertMissingLock = (result, label) => {
  if (result.details?.ok !== false) throw new Error(`${label} unexpectedly armed: ${JSON.stringify(result.details)}`);
  if (!result.details.message.includes("no live session holds the lock")) {
    throw new Error(`${label} missing no-live-session guidance: ${result.details.message}`);
  }
  if (!result.details.message.includes("bin/mx-session-start.sh") || !result.details.message.includes("re-arm")) {
    throw new Error(`${label} missing reclaim and re-arm guidance: ${result.details.message}`);
  }
  if (result.details.message.includes("held by another orchestrator session")) {
    throw new Error(`${label} was misreported as a live other holder: ${result.details.message}`);
  }
};

if (existsSync(lock)) unlinkSync(lock);
assertMissingLock(await callArm(), "absent lock");
writeFileSync(lock, "999999\n");
assertMissingLock(await callArm(), "dead lock holder");

const other = spawn(process.execPath, ["-e", "setInterval(() => {}, 1000)"], { stdio: "ignore" });
try {
  writeFileSync(lock, `${other.pid}\n`);
  const liveOther = await callArm();
  if (liveOther.details?.ok !== false) throw new Error(`live other holder unexpectedly armed: ${JSON.stringify(liveOther.details)}`);
  if (liveOther.details.message !== "watcher: read-only - session lock is held by another orchestrator session") {
    throw new Error(`unexpected live-other response: ${liveOther.details.message}`);
  }
} finally {
  other.kill("SIGTERM");
}

if (existsSync(process.env.MX_ARM_LOG)) throw new Error("watcher arm ran without lock ownership");
writeFileSync(lock, `${process.pid}\n`);
const owned = await callArm();
if (owned.details?.ok !== true || !owned.details.message.includes("started Pi extension arm child")) {
  throw new Error(`owned lock did not arm: ${JSON.stringify(owned.details)}`);
}
for (let i = 0; i < 250 && !existsSync(process.env.MX_ARM_LOG); i += 1) {
  await new Promise((resolve) => setTimeout(resolve, 20));
}
if (!existsSync(process.env.MX_ARM_LOG)) throw new Error("owned lock did not run the watcher arm");
EOF
)
  status=$?
  expect_code 0 "$status" "Pi watcher arm must distinguish owned, live-other, and missing or dead session locks"
  [ -z "$out" ] || fail "Pi lock-ownership arm test printed output: $out"
  pass "Pi watcher arm distinguishes all session lock ownership states"
}

test_pi_process_exit_cleanup_listener_lifecycle() {
  local repo home plugin out status
  repo="$TMP_ROOT/pi-exit-listener-root"
  home="$TMP_ROOT/pi-exit-listener-home"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_pi_watch_extension_fixture "$repo"
  plugin="$repo/.pi/extensions/mx-primary-pi-watch.ts"
  : > "$repo/bin/mx-watch-arm.sh"
  chmod +x "$repo/bin/mx-watch-arm.sh"
  out=$(PLUGIN="$plugin" MX_HOME="$home" MX_ROOT_OVERRIDE="$repo" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";

const handlers = new Map();
const pi = {
  on(event, handler) {
    handlers.set(event, handler);
  },
  registerCommand() {},
  registerTool() {},
  sendUserMessage: async () => {},
};
const before = process.listenerCount("exit");
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
if (process.listenerCount("exit") !== before + 1) {
  throw new Error("Pi extension did not install exactly one process-exit fallback");
}
await handlers.get("session_shutdown")?.({ type: "session_shutdown" }, {});
if (process.listenerCount("exit") !== before) {
  throw new Error("session_shutdown did not remove the process-exit fallback");
}
EOF
)
  status=$?
  expect_code 0 "$status" "Pi cleanup fallback listener must install once and unregister on session shutdown"
  [ -z "$out" ] || fail "Pi listener-lifecycle test printed output: $out"
  pass "Pi process-exit cleanup listener has a bounded lifecycle"
}

test_pi_process_exit_cleanup_stops_arm_child() {
  local repo home plugin cleanup_log pid_file out status pid i
  repo="$TMP_ROOT/pi-process-exit-root"
  home="$TMP_ROOT/pi-process-exit-home"
  cleanup_log="$TMP_ROOT/pi-process-exit-cleaned"
  pid_file="$TMP_ROOT/pi-process-exit-child.pid"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_pi_watch_extension_fixture "$repo"
  plugin="$repo/.pi/extensions/mx-primary-pi-watch.ts"
  cat > "$repo/bin/mx-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
trap 'printf "cleaned\n" > "$MX_CLEANUP_LOG"; exit 0' TERM
# The Node parent exits as soon as the PID file exists.
printf '%s\n' "$$" > "$MX_CHILD_PID_FILE.tmp" || exit 1
mv "$MX_CHILD_PID_FILE.tmp" "$MX_CHILD_PID_FILE" || exit 1
while :; do sleep 1; done
SH
  chmod +x "$repo/bin/mx-watch-arm.sh"
  out=$(PLUGIN="$plugin" MX_HOME="$home" MX_ROOT_OVERRIDE="$repo" MX_CLEANUP_LOG="$cleanup_log" MX_CHILD_PID_FILE="$pid_file" node --input-type=module 2>&1 <<'EOF'
import { existsSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "mx_watch_arm_pi") tool = candidate;
  },
  sendUserMessage: async () => {},
};
writeFileSync(`${process.env.MX_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
await tool.execute("tool-call-exit", {}, undefined, undefined, {});
for (let i = 0; i < 250 && !existsSync(process.env.MX_CHILD_PID_FILE); i += 1) {
  await new Promise((resolve) => setTimeout(resolve, 20));
}
if (!existsSync(process.env.MX_CHILD_PID_FILE)) throw new Error("arm child did not start");
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "Pi process exit must run the watcher cleanup fallback"
  [ -z "$out" ] || fail "Pi process-exit cleanup test printed output: $out"
  pid=$(cat "$pid_file")
  [ -n "$pid" ] || fail "Pi arm child did not record its PID"
  # The TERM trap writes the marker before exit. Wait for both observations
  # within the same budget so a child still exiting is not mistaken for a leak.
  i=0
  while [ "$i" -lt 250 ] && { [ ! -f "$cleanup_log" ] || kill -0 "$pid" 2>/dev/null; }; do
    sleep 0.02
    i=$((i + 1))
  done
  [ -f "$cleanup_log" ] || fail "Pi process-exit fallback did not deliver TERM to the arm child"
  if kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid" 2>/dev/null || true
    fail "Pi arm child $pid survived process-exit cleanup"
  fi
  pass "Pi process-exit cleanup stops the attached arm child"
}

test_pi_two_event_cycles_preserve_idle_silence() {
  local repo="$TMP_ROOT/pi-two-event-root" home="$TMP_ROOT/pi-two-event-home" out status
  install_pi_watch_extension_fixture "$repo"
  mkdir -p "$home/state" "$home/config"
  : > "$home/state/task.meta"
  cat > "$repo/bin/mx-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
set -eu
N=1
[ ! -f "$MX_HOME/state/count" ] || N=$(( $(cat "$MX_HOME/state/count") + 1 ))
echo "$N" > "$MX_HOME/state/count"
echo "arm=$N pid=$$ predecessor=${MX_WATCH_PREDECESSOR_ARM_PID:-none}" >> "$MX_HOME/state/arm.log"
trap 'exit 0' TERM INT
if [ "$N" = 1 ]; then
  printf 'signal: relayed parent outcomes wake-00000000000000000001\n'
  exit 0
fi
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
while [ ! -e "$MX_HOME/state/event-$N" ]; do sleep 0.02; done
printf 'signal: fixture-event-%s\n' "$N"
SH
  chmod +x "$repo/bin/mx-watch-arm.sh"
  out=$(MX_RUST_BIN="${MX_RUST_BIN:-$ROOT/target/release/mx}" PLUGIN="$repo/.pi/extensions/mx-primary-pi-watch.ts" MX_HOME="$home" MX_ROOT_OVERRIDE="$repo" NODE_NO_WARNINGS=1 node --input-type=module <<'JS'
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
let tool;
const wakes = [];
const handlers = new Map();
const pause = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const armLog = `${process.env.MX_HOME}/state/arm.log`;
const rows = () => existsSync(armLog) ? readFileSync(armLog, "utf8").trim().split("\n") : [];
async function waitFor(predicate) {
  for (let i = 0; i < 400; i += 1) {
    if (predicate()) return;
    await pause(10);
  }
  throw new Error("timed out waiting for event delivery");
}
const pi = {
  on(event, handler) { handlers.set(event, handler); },
  registerCommand() {},
  registerTool(candidate) { tool = candidate; },
  async sendUserMessage(content, options) {
    wakes.push({ content, options, arms: rows().length });
  },
};
writeFileSync(`${process.env.MX_HOME}/state/.lock`, `${process.pid}\n`);
const inbox = `${process.env.MX_HOME}/state/wake-inbox`;
const event = "wake-00000000000000000001";
mkdirSync(inbox);
writeFileSync(`${inbox}/${event}.json`, JSON.stringify({
  schema: "mx-wake-inbox.v1", event_id: event, acknowledged_at: 1,
  record: { epoch: 1, sequence: 1, kind: "signal", key: "message-fixture", payload: "fixture report" },
  claim: null, disposition: { kind: "handled", recorded_at: 1, detail: "already handled" },
  disposition_history: [],
}));
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
writeFileSync(`${process.env.MX_HOME}/state/.pi-watch-failure`, "Pi follow-up delivery failed: retained fixture\n");
await handlers.get("agent_end")?.({}, {});
if (rows().length !== 2) throw new Error("retained close reported readiness before its successor");
if (!existsSync(`${process.env.MX_HOME}/state/.pi-watch-failure`)) throw new Error("readiness erased transport failure");
await pause(300);
if (wakes.length || rows().length !== 2) throw new Error("acknowledged retained wake replayed or idle successor started");
for (let cycle = 1; cycle <= 2; cycle += 1) {
  const arm = cycle + 1;
  writeFileSync(`${process.env.MX_HOME}/state/event-${arm}`, "event\n");
  await waitFor(() => wakes.length === cycle);
  if (existsSync(`${process.env.MX_HOME}/state/.pi-watch-failure`)) throw new Error("successful delivery retained old transport failure");
  const wake = wakes[cycle - 1];
  if (rows().length !== arm + 1 || wake.arms !== arm + 1) {
    throw new Error("successor was not established before delivery");
  }
  if (!wake.content.includes(`fixture-event-${arm}`) || wake.options.deliverAs !== "followUp") {
    throw new Error("incorrect typed event wake");
  }
  await pause(150);
  if (wakes.length !== cycle || rows().length !== arm + 1) throw new Error("idle successor loop");
}
await handlers.get("session_shutdown")?.({}, {});
console.log("PASS native initial turn end, two extension-owned successors, shutdown");
JS
  )
  status=$?
  expect_code 0 "$status" "Pi two event cycles must preserve idle silence and host-owned continuation"
  assert_contains "$out" "PASS native initial turn end" "Pi model arm was replayed"
  pass "Pi two event cycles preserve idle silence and extension-owned successors"
}

test_pi_native_startup_timeout_can_repair() {
  local repo="$TMP_ROOT/pi-native-timeout-root" home="$TMP_ROOT/pi-native-timeout-home" out status
  install_pi_watch_extension_fixture "$repo"
  mkdir -p "$home/state" "$home/config"
  : > "$home/state/task.meta"
  printf '1\t1\tsignal\tretained\tdone\n' > "$home/state/.wake-queue"
  cat > "$repo/bin/mx-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
trap 'exit 0' TERM INT
if [ ! -f "$MX_HOME/state/first" ]; then
  : > "$MX_HOME/state/first"
  while :; do sleep .02; done
fi
printf 'watcher: started pid=%s\n' "$$"
while :; do sleep .02; done
SH
  chmod +x "$repo/bin/mx-watch-arm.sh"
  out=$(MX_RUST_BIN="${MX_RUST_BIN:-$ROOT/target/release/mx}" PLUGIN="$repo/.pi/extensions/mx-primary-pi-watch.ts" MX_HOME="$home" MX_ROOT_OVERRIDE="$repo" MX_PI_ARM_READY_TIMEOUT_MS=100 NODE_NO_WARNINGS=1 node --input-type=module <<'JS'
import { existsSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
let tool;
const handlers = new Map(), wakes = [];
const pi = { on(event, handler) { handlers.set(event, handler); }, registerCommand() {},
  registerTool(candidate) { tool = candidate; }, async sendUserMessage(message) { wakes.push(message); } };
writeFileSync(`${process.env.MX_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href); mod.default(pi);
await handlers.get("agent_end")({}, {});
if (!wakes.some(message => message.includes("did not establish a ready watcher"))) throw new Error("startup failure hidden");
const repair = await tool.execute();
if (!repair.details.message.includes("started Pi extension arm child 2")) throw new Error(`repair retained unready child: ${repair.details.message}`);
if (!existsSync(`${process.env.MX_HOME}/state/.wake-queue`)) throw new Error("pending event lost");
await handlers.get("session_shutdown")({}, {});
console.log("PASS native startup timeout retires owned child and permits repair");
JS
  )
  status=$?
  expect_code 0 "$status" "native first-cycle readiness timeout must permit explicit repair"
  assert_contains "$out" "PASS native startup timeout" "native startup repair result missing"
  pass "Pi native startup timeout retains events and permits repair"
}

test_pi_relay_repair_and_large_group_acknowledgement() {
  local repo="$TMP_ROOT/pi-relay-retry-root" home="$TMP_ROOT/pi-relay-retry-home" out status
  install_pi_watch_extension_fixture "$repo"
  mkdir -p "$home/state/wake-inbox"
  : > "$home/state/task.meta"
  cat > "$repo/bin/mx-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
set -eu
if [ "${1:-}" = --record-relayed-wakes ]; then
  cat >> "$MX_HOME/state/receipts"
  exit 0
fi
n=1
[ ! -f "$MX_HOME/state/arm-count" ] || n=$(( $(cat "$MX_HOME/state/arm-count") + 1 ))
printf '%s\n' "$n" > "$MX_HOME/state/arm-count"
printf '%s\n' "$MX_WATCH_IN_FLIGHT_RELAYED_EVENTS" > "$MX_HOME/state/exclusions-$n"
if [ "$n" -le 2 ]; then
  while [ ! -f "$MX_HOME/state/offer-$n" ]; do sleep .02; done
  cat "$MX_HOME/state/offer-$n"
  exit 0
fi
trap 'exit 0' TERM INT
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
while :; do sleep .02; done
SH
  chmod +x "$repo/bin/mx-watch-arm.sh"
  out=$(PLUGIN="$repo/.pi/extensions/mx-primary-pi-watch.ts" MX_HOME="$home" MX_ROOT_OVERRIDE="$repo" NODE_NO_WARNINGS=1 node --input-type=module <<'JS'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const state = `${process.env.MX_HOME}/state`;
const handlers = new Map();
const warnings = [];
const attempts = [];
const receipt = `${state}/receipts`;
let command;
let queued = false;
const history = [];
const ctx = {
  ui: { notify(message) { warnings.push(message); } },
  isIdle: () => true,
  hasPendingMessages: () => queued,
  sessionManager: { getBranch: () => history },
};
const pi = {
  on(event, handler) { handlers.set(event, handler); },
  registerCommand(_name, options) { command = options.handler; },
  registerTool() {},
  async sendUserMessage(content) {
    attempts.push(content);
    if (attempts.length === 1) throw new Error("injected first delivery rejection");
    const message = { role: "user", content: [{ type: "text", text: content }] };
    history.push({ type: "message", message });
    handlers.get("message_start")({ message }, ctx);
  },
};
function offer(start, n, settled) {
  const ids = Array.from({ length: 10 }, (_, i) => `wake-${String(start + i).padStart(20, "0")}`);
  const events = Object.fromEntries(ids.map((id) => [id, 0]));
  for (const id of ids.slice(0, settled)) {
    writeFileSync(`${state}/wake-inbox/${id}.json`, JSON.stringify({
      schema: "mx-wake-inbox.v1", event_id: id, acknowledged_at: 1, disposition_history: [],
    }));
  }
  writeFileSync(`${state}/offer-${n}`, `relayed-wake-events: ${JSON.stringify(events)}\nsignal: relayed parent outcomes ${ids.slice(0, 8).join(" ")} and 2 more\n`);
  return ids;
}
async function waitFor(predicate) {
  for (let i = 0; i < 400; i += 1) {
    if (predicate()) return;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error("timed out waiting for a native fixture event");
}
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
offer(1, 1, 10);
const second = offer(11, 2, 8);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
await command("", ctx);
await waitFor(() => warnings.some((message) => message.includes("first delivery rejection")));
if (attempts.length !== 1 || !attempts[0].includes(second[0])) throw new Error("large acknowledged group was replayed or partly acknowledged group was lost");
const held = JSON.parse(readFileSync(`${state}/exclusions-3`, "utf8"));
if (!second.every((id) => held[id] === 0) || existsSync(receipt)) throw new Error("premature receipt or incomplete in-flight exclusions");
queued = true;
await command("", ctx);
if (attempts.length !== 1) throw new Error("retry duplicated a potentially queued input");
queued = false;
await command("", ctx);
await waitFor(() => existsSync(receipt));
if (attempts.length !== 2 || attempts[0] !== attempts[1]) throw new Error("repair changed the exact input");
const recorded = JSON.parse(readFileSync(receipt, "utf8").trim().slice("relayed-wake-events: ".length));
if (!second.every((id) => recorded[id] === 0)) throw new Error("receipt omitted group members");
await command("", ctx);
if (attempts.length !== 2 || existsSync(`${state}/.pi-watch-failure`)) throw new Error("observed input retried or failure remained");
handlers.get("session_shutdown")({}, ctx);
console.log("PASS rejected group retries only after native reconciliation");
JS
  )
  status=$?
  expect_code 0 "$status" "Pi large group must survive a rejected attempt, reconcile, and avoid duplicates"
  assert_contains "$out" "PASS rejected group" "Pi relay repair result missing"
  pass "Pi suppresses acknowledged large groups and repairs rejected delivery exactly once"
}

test_source_extensions_share_checkout_lock() {
  local repo="$TMP_ROOT/source-lock"
  install_pi_watch_extension_fixture "$repo"
  mkdir -p "$repo/cli/Runtime" "$repo/state"
  cp "$ROOT/cli/Runtime/.pi/extensions/mx-primary-turnend-guard.ts" "$repo/.pi/extensions/"
  mv "$repo/.pi" "$repo/cli/Runtime/"
  ln -s ../../bin "$repo/cli/Runtime/bin"
  env -i PATH="$PATH" NODE_NO_WARNINGS=1 node --input-type=module - "$repo" <<'JS' \
    || fail "direct Pi startup split the session lock and readiness markers"
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const root = process.argv[2];
const assets = `${root}/cli/Runtime`;
writeFileSync(`${root}/state/.lock`, `${process.pid}\n`);
for (const name of ["mx-primary-pi-watch", "mx-primary-turnend-guard"]) {
  const plugin = await import(pathToFileURL(`${assets}/.pi/extensions/${name}.ts`).href);
  plugin.default({ on() {} });
}
for (const kind of ["watch", "turnend"]) {
  const marker = `state/.pi-${kind}-extension-loaded`;
  const pid = readFileSync(`${root}/${marker}`, "utf8").split("\n")[1];
  if (pid !== String(process.pid) || existsSync(`${assets}/${marker}`)) {
    throw new Error(`misplaced readiness marker ${kind}`);
  }
}
JS
  pass "direct Pi startup keeps both readiness markers beside the checkout lock"
}

test_source_extensions_share_checkout_lock
test_pi_relay_repair_and_large_group_acknowledgement

test_pi_native_startup_timeout_can_repair
test_pi_two_event_cycles_preserve_idle_silence
test_tracked_extension_present_and_self_hashing
test_spawn_template_mentions_pi_watch_placeholder
test_pi_extension_reports_external_healthy_watcher
test_pi_tool_returns_agent_tool_result
test_pi_redundant_tool_call_is_owned_noop
test_pi_scheduled_retry_call_is_owned_noop
test_pi_actionable_close_starts_single_successor_before_delivery
test_pi_hung_successor_falls_back_to_typed_wake
test_pi_unretired_successor_falls_back_without_retry
test_pi_late_unretired_close_resumes_supervision
test_pi_empty_close_retries_instead_of_disappearing
test_pi_established_empty_close_honors_retry_limit
test_pi_actionable_close_rechecks_session_lock
test_pi_arm_distinguishes_session_lock_ownership
test_pi_process_exit_cleanup_listener_lifecycle
test_pi_process_exit_cleanup_stops_arm_child
