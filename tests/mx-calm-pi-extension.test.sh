#!/usr/bin/env bash
# Focused rendering, lifecycle, persistence, and interactive TUI checks for /calm.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(mx_test_tmproot mx-calm-pi-extension)
EXT="$ROOT/cli/Runtime/.pi/extensions/mx-calm.ts"
ASSISTANT_LAYOUT="$ROOT/cli/Runtime/.pi/extensions/lib/mx-calm-assistant-layout.ts"
OPERATIONAL_USER_LAYOUT="$ROOT/cli/Runtime/.pi/extensions/lib/mx-calm-operational-user-layout.ts"
VISIBILITY="$ROOT/cli/Runtime/.pi/extensions/lib/mx-calm-visibility.ts"
WATCH_EXT="$ROOT/cli/Runtime/.pi/extensions/mx-primary-pi-watch.ts"
OPERATIONAL_INPUT="$ROOT/bin/mx-operational-input.sh"
PI_OPERATIONAL_INPUT="$ROOT/cli/Runtime/.pi/extensions/lib/mx-operational-input.ts"
PI_PACKAGE_DIR=${MX_PI_PACKAGE_DIR:-"$(npm root -g 2>/dev/null)/@earendil-works/pi-coding-agent"}
if [ -z "${MX_PI_PACKAGE_DIR:-}" ] && command -v node >/dev/null 2>&1 && command -v pi >/dev/null 2>&1; then
  resolved_package=$(node - "$(command -v pi)" <<'JS'
const { existsSync, realpathSync } = require("node:fs");
const { basename, dirname, join } = require("node:path");
for (let path = dirname(realpathSync(process.argv[2])); path !== dirname(path); path = dirname(path)) {
  if (basename(path) === "pi-coding-agent" && existsSync(join(path, "package.json"))) {
    console.log(path);
    break;
  }
}
JS
  )
  if [ -n "$resolved_package" ]; then PI_PACKAGE_DIR=$resolved_package; fi
fi
TMUX_SOCKET="mx-calm-$$"
TMUX_SESSION="mx-calm-e2e"

cleanup() {
  if command -v tmux >/dev/null 2>&1; then
    tmux -L "$TMUX_SOCKET" kill-server 2>/dev/null || true
  fi
  mx_test_cleanup
}
trap cleanup EXIT

require_pi_compatibility() {
  case "$1" in
    0.81.1|1.9.0) ;;
    *) fail "Pi Calm fixtures cover Pi 0.81.1 and 1.9.0, found $1" ;;
  esac
}

link_pi_fixture_packages() {
  local modules=$1 package directory
  ln -s "$PI_PACKAGE_DIR" "$modules/@earendil-works/pi-coding-agent"
  for package in @earendil-works/pi-tui typebox; do
    directory=$(node - "$PI_PACKAGE_DIR" "$package" <<'JS'
const { existsSync } = require("node:fs");
const { createRequire } = require("node:module");
const { join, resolve } = require("node:path");
const [root, name] = process.argv.slice(2);
const fromPi = createRequire(resolve(root, "package.json"));
const directory = fromPi.resolve.paths(name)
  .map((search) => join(search, name))
  .find((candidate) => existsSync(join(candidate, "package.json")));
if (!directory) process.exit(1);
console.log(directory);
JS
    ) || fail "installed Pi package dependency $package could not be resolved"
    ln -s "$directory" "$modules/$package"
  done
}

wait_for_text() {
  local file=$1 i=0 text all_present
  shift
  while [ "$i" -lt 120 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$file" 2>/dev/null || true
    all_present=true
    for text in "$@"; do
      if ! grep -Fq -- "$text" "$file"; then
        all_present=false
        break
      fi
    done
    [ "$all_present" = true ] && return 0
    sleep 0.05
    i=$((i + 1))
  done
  return 1
}

find_chrome() {
  local candidate
  local override=${MX_TEST_CHROME_BIN:-${MX_CHROME_BIN:-}}
  if [ -n "$override" ] && [ -x "$override" ]; then
    printf '%s\n' "$override"
    return 0
  fi
  for candidate in \
    google-chrome \
    google-chrome-stable \
    chromium \
    chromium-browser \
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
  do
    if command -v "$candidate" >/dev/null 2>&1; then
      command -v "$candidate"
      return 0
    fi
  done
  return 1
}

test_static_contract() {
  local text assistant_layout operational_user_layout visibility watch operational
  assert_present "$EXT" "tracked Pi calm extension is missing"
  assert_present "$ASSISTANT_LAYOUT" "tracked Pi Calm assistant-layout adapter is missing"
  assert_present "$OPERATIONAL_USER_LAYOUT" "tracked Pi Calm operational-user layout adapter is missing"
  assert_present "$VISIBILITY" "tracked Pi calm visibility policy is missing"
  text=$(cat "$EXT")
  assistant_layout=$(cat "$ASSISTANT_LAYOUT")
  operational_user_layout=$(cat "$OPERATIONAL_USER_LAYOUT")
  visibility=$(cat "$VISIBILITY")
  watch=$(cat "$WATCH_EXT")
  operational=$(cat "$PI_OPERATIONAL_INPUT")
  assert_contains "$text" 'pi.registerCommand("calm"' "Pi calm extension does not register /calm"
  assert_contains "$text" 'pi.on("session_start"' "Pi calm extension does not restore presentation on every session start"
  assert_contains "$text" 'loadCalmPreference()' "Pi calm extension does not restore the home-persistent toggle choice"
  assert_contains "$text" 'persistCalmPreference(active)' "Pi calm extension does not persist the maintainer's toggle choice"
  assert_not_contains "$text" 'setCalmPresentation(false)' "Pi calm extension still resets the toggle on session start"
  assert_contains "$text" 'ctx.ui.setToolsExpanded(!expanded)' "Pi calm extension does not redraw existing custom entries"
  assert_contains "$text" 'ctx.ui.setToolsExpanded(expanded)' "Pi calm extension does not restore Ctrl+O state after redraw"
  assert_not_contains "$text" 'ctx.navigateTree' "Pi calm extension reconstructs the transcript and drops transient diagnostics"
  assert_not_contains "$visibility" 'deliverMultplxSyntheticInput' "Pi calm visibility policy can still replace operational input semantics"
  assert_not_contains "$visibility" 'classifyMultplxSyntheticInput' "Pi calm visibility policy still classifies operational input for interception"
  assert_contains "$text" 'ctx.ui.setWorkingVisible(true)' "Pi calm extension does not preserve Pi's live working row"
  assert_not_contains "$text" 'ctx.ui.setWorkingVisible(!active)' "Pi calm extension still hides Pi's live working row"
  assert_contains "$text" 'ctx.ui.setHiddenThinkingLabel(active ? "" : undefined)' "Pi calm extension does not hide collapsed thinking labels"
  assert_contains "$text" 'installCalmAssistantLayout()' "Pi Calm extension does not install its zero-height assistant layout"
  assert_contains "$text" 'installCalmOperationalUserLayout()' "Pi Calm extension does not install its operational-user layout"
  assert_contains "$assistant_layout" 'AssistantMessageComponent.prototype.updateContent' "Pi Calm assistant layout does not control the exported component presentation path"
  assert_contains "$assistant_layout" 'block.type !== "thinking"' "Pi Calm assistant layout does not remove thinking from its presentation copy"
  assert_contains "$operational_user_layout" 'InteractiveMode.prototype' "Pi Calm operational-user layout does not control the transcript owner"
  assert_contains "$operational_user_layout" 'classifyMultplxCurrentOperationalText(text)' "Pi Calm operational-user layout bypasses canonical current classification"
  assert_contains "$operational_user_layout" 'text.includes("\u2063")' "Pi Calm operational-user layout spawns its classifier for ordinary maintainer rows"
  assert_contains "$operational_user_layout" '"\u2063Supervisor escalate ("' "Pi Calm operational-user layout lost the narrow legacy marker"
  assert_contains "$operational_user_layout" 'hidesOperationalInput()' "Pi Calm operational-user row does not use presentation-only hiding"
  assert_not_contains "$operational_user_layout" 'MULTPLX_OP: ' "Pi Calm operational-user layout duplicates the canonical marker grammar"
  assert_not_contains "$text" 'calm transcript' "Pi calm extension still adds a persistent Calm status row"
  assert_not_contains "$text" 'pi.on("input"' "Pi calm extension still intercepts semantic input"
  assert_not_contains "$text" 'sendMessage' "Pi calm extension still replaces user-role input with custom context"
  assert_contains "$text" 'ctx.ui.onTerminalInput' "Pi calm extension does not scope export rendering to terminal submissions"
  assert_contains "$text" 'getKeybindings().matches(data, "tui.input.submit")' "Pi calm export boundary ignores the active submit keybinding"
  assert_contains "$text" 'input !== "/share"' "Pi calm export boundary does not cover /share"
  assert_not_contains "$text" 'MULTPLX_PI_LAUNCH_BRIEF_ENV' "Pi calm presentation still depends on launch-input provenance"
  assert_contains "$text" 'renderShell: "self"' "Pi calm extension cannot remove complete built-in tool shells"
  assert_contains "$visibility" 'CALM_VISIBLE_CLASSES' "Pi calm policy does not centralize its visibility allowlist"
  assert_contains "$operational" 'mx-operational-input.sh' "Pi adapter does not delegate to the canonical cross-language owner"
  assert_not_contains "$visibility" 'MULTPLX WATCHER WAKE:' "current Calm classification still matches watcher payload prose"
  assert_not_contains "$visibility" 'TURN WOULD END BLIND' "current Calm classification still matches turn-end payload prose"
  # shellcheck disable=SC2016 # Backticks are literal prompt markup.
  assert_not_contains "$visibility" 'Run `bin/mx-session-start.sh`' "current Calm classification still matches session-start payload prose"
  assert_not_contains "$visibility" 'MULTPLX_OP: ' "current Calm classification duplicates the canonical marker grammar"
  assert_contains "$watch" 'calmHides("assistant-tool-call")' "Multplx watcher tool does not participate in Calm presentation"
  assert_contains "$watch" 'renderShell: "self"' "Multplx watcher tool cannot remove its complete shell"
  for name in Read Bash Edit Write Grep Find Ls; do
    assert_contains "$text" "create${name}ToolDefinition" "Pi calm extension does not wrap the $name built-in"
  done
  pass "Pi calm extension is presentation-only with one persisted visibility choice, no Calm status row, native working visibility, supported redraw controls, and the Multplx watcher-tool integration"
}

test_home_resolution() {
  local fixture out status version
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    echo "skip: node or npm not found for Pi calm home-resolution test"
    return 0
  fi
  if [ ! -f "$PI_PACKAGE_DIR/package.json" ]; then
    echo "skip: installed @earendil-works/pi-coding-agent package not found"
    return 0
  fi
  version=$(node -p "require('$PI_PACKAGE_DIR/package.json').version")
  require_pi_compatibility "$version"

  fixture="$TMP_ROOT/home-resolution"
  mkdir -p \
    "$fixture/project/.pi/extensions/lib" \
    "$fixture/project/node_modules/@earendil-works" \
    "$fixture/override" \
    "$fixture/launch-cwd"
  cp "$EXT" "$fixture/project/.pi/extensions/mx-calm.ts"
  cp "$ASSISTANT_LAYOUT" "$fixture/project/.pi/extensions/lib/mx-calm-assistant-layout.ts"
  cp "$OPERATIONAL_USER_LAYOUT" "$fixture/project/.pi/extensions/lib/mx-calm-operational-user-layout.ts"
  cp "$VISIBILITY" "$fixture/project/.pi/extensions/lib/mx-calm-visibility.ts"
  cp "$PI_OPERATIONAL_INPUT" "$fixture/project/.pi/extensions/lib/mx-operational-input.ts"
  link_pi_fixture_packages "$fixture/project/node_modules"
  printf '%s\n' '{"type":"module"}' >"$fixture/project/package.json"
  mkdir -p "$fixture/project/cli/Runtime" "$fixture/project/bin"
  cp -R "$fixture/project/.pi" "$fixture/project/cli/Runtime/"
  ln -s ../../bin "$fixture/project/cli/Runtime/bin"

  out=$(cd "$fixture/launch-cwd" && \
    EXT="$fixture/project/.pi/extensions/mx-calm.ts" \
    OVERRIDE_HOME="$fixture/override" \
    EXTENSION_HOME="$fixture/project" \
    node --input-type=module 2>&1 <<'JS'
import { existsSync, readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let extension = await import(`${pathToFileURL(process.env.EXT).href}?home=${Date.now()}`);

function registerCalm() {
  const handlers = new Map();
  let calmCommand;
  const pi = {
    events: {
      emit() {},
      on() {},
    },
    on(event, handler) {
      handlers.set(event, handler);
    },
    registerCommand(name, command) {
      if (name === "calm") calmCommand = command;
    },
    registerEntryRenderer() {},
    registerTool() {},
  };
  extension.default(pi);
  if (!calmCommand || !handlers.has("session_start")) {
    throw new Error("Calm extension did not register its command and session handler");
  }
  return { calmCommand, sessionStart: handlers.get("session_start") };
}

const context = {
  ui: {
    getEditorText() {
      return "";
    },
    getToolsExpanded() {
      return false;
    },
    onTerminalInput() {
      return () => {};
    },
    setHiddenThinkingLabel() {},
    setStatus() {},
    setToolsExpanded() {},
    setWorkingVisible() {},
  },
};

delete process.env.MX_HOME;
delete process.env.MX_CONFIG_OVERRIDE;
process.env.MX_ROOT_OVERRIDE = process.env.OVERRIDE_HOME;
let calm = registerCalm();
calm.sessionStart({ reason: "startup" }, context);
await calm.calmCommand.handler("", context);
if (readFileSync(`${process.env.OVERRIDE_HOME}/config/calm`, "utf8") !== "on\n") {
  throw new Error("Calm ignored MX_ROOT_OVERRIDE when MX_HOME was unset");
}

delete process.env.MX_ROOT_OVERRIDE;
calm = registerCalm();
calm.sessionStart({ reason: "startup" }, context);
await calm.calmCommand.handler("", context);
if (readFileSync(`${process.env.EXTENSION_HOME}/config/calm`, "utf8") !== "on\n") {
  throw new Error("Calm did not derive the Multplx home from its extension path");
}
const source = `${process.env.EXTENSION_HOME}/cli/Runtime`;
extension = await import(pathToFileURL(`${source}/.pi/extensions/mx-calm.ts`).href);
calm = registerCalm();
calm.sessionStart({ reason: "startup" }, context);
await calm.calmCommand.handler("", context);
if (readFileSync(`${process.env.EXTENSION_HOME}/config/calm`, "utf8") !== "off\n" ||
    existsSync(`${source}/config/calm`)) {
  throw new Error("direct source startup split the persistent Calm preference");
}
if (existsSync(`${process.cwd()}/config/calm`)) {
  throw new Error("Calm wrote its preference under Pi's launch directory");
}
JS
)
  status=$?
  [ "$status" -eq 0 ] || fail "Pi calm home resolution failed: $out"
  [ -z "$out" ] || fail "Pi calm home-resolution test printed output: $out"
  pass "Pi calm resolves its persistent home independently of Pi's launch directory"
}

test_rendering_and_session_lifecycle() {
  local fixture out status version
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    echo "skip: node or npm not found for Pi calm renderer test"
    return 0
  fi
  if [ ! -f "$PI_PACKAGE_DIR/package.json" ]; then
    echo "skip: installed @earendil-works/pi-coding-agent package not found"
    return 0
  fi
  version=$(node -p "require('$PI_PACKAGE_DIR/package.json').version")
  require_pi_compatibility "$version"

  fixture="$TMP_ROOT/renderer"
  mkdir -p "$fixture/home" "$fixture/lib" "$fixture/node_modules/@earendil-works"
  cp "$EXT" "$fixture/mx-calm.ts"
  cp "$ASSISTANT_LAYOUT" "$fixture/lib/mx-calm-assistant-layout.ts"
  cp "$OPERATIONAL_USER_LAYOUT" "$fixture/lib/mx-calm-operational-user-layout.ts"
  cp "$VISIBILITY" "$fixture/lib/mx-calm-visibility.ts"
  cp "$ROOT/cli/Runtime/.pi/extensions/lib/mx-operational-input.ts" "$fixture/lib/mx-operational-input.ts"
  cp "$WATCH_EXT" "$fixture/mx-primary-pi-watch.ts"
  link_pi_fixture_packages "$fixture/node_modules"
  printf '%s\n' '{"type":"module"}' >"$fixture/package.json"
  cat >"$fixture/operational-input-probe.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1-}" >>"$MX_OPERATIONAL_INPUT_CALLS"
exec "$MX_OPERATIONAL_INPUT_OWNER" "$@"
SH
  chmod +x "$fixture/operational-input-probe.sh"

  out=$(cd "$fixture" && EXT="$fixture/mx-calm.ts" WATCH_EXT="$fixture/mx-primary-pi-watch.ts" MX_HOME="$fixture/home" MX_OPERATIONAL_INPUT_SCRIPT="$fixture/operational-input-probe.sh" MX_OPERATIONAL_INPUT_OWNER="$OPERATIONAL_INPUT" MX_OPERATIONAL_INPUT_CALLS="$fixture/operational-input-calls" PI_PACKAGE_DIR="$PI_PACKAGE_DIR" node --input-type=module 2>&1 <<'JS'
import { readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const packageRoot = process.env.PI_PACKAGE_DIR;
const [{ AssistantMessageComponent }, { CustomEntryComponent }, { ToolExecutionComponent }, { UserMessageComponent }, { InteractiveMode }, { initTheme, theme }, { Text, getKeybindings, setCapabilities }, { createToolHtmlRenderer }] = await Promise.all([
  import(pathToFileURL(`${packageRoot}/dist/modes/interactive/components/assistant-message.js`).href),
  import(pathToFileURL(`${packageRoot}/dist/modes/interactive/components/custom-entry.js`).href),
  import(pathToFileURL(`${packageRoot}/dist/modes/interactive/components/tool-execution.js`).href),
  import(pathToFileURL(`${packageRoot}/dist/modes/interactive/components/user-message.js`).href),
  import(pathToFileURL(`${packageRoot}/dist/modes/interactive/interactive-mode.js`).href),
  import(pathToFileURL(`${packageRoot}/dist/modes/interactive/theme/theme.js`).href),
  import("@earendil-works/pi-tui"),
  import(pathToFileURL(`${packageRoot}/dist/core/export-html/tool-renderer.js`).href),
]);
initTheme("dark");
setCapabilities({ images: null, trueColor: true, hyperlinks: false });

const tools = [];
const handlers = new Map();
const entryRenderers = new Map();
const eventListeners = new Map();
let calmCommand;
const pi = {
  events: {
    emit(name, data) {
      for (const listener of eventListeners.get(name) ?? []) listener(data);
    },
    on(name, listener) {
      const listeners = eventListeners.get(name) ?? [];
      listeners.push(listener);
      eventListeners.set(name, listeners);
    },
  },
  on(event, handler) {
    const eventHandlers = handlers.get(event) ?? [];
    eventHandlers.push(handler);
    handlers.set(event, eventHandlers);
  },
  registerCommand(name, command) {
    if (name === "calm") calmCommand = command;
  },
  registerEntryRenderer(customType, renderer) {
    entryRenderers.set(customType, renderer);
  },
  registerTool(tool) {
    tools.push(tool);
  },
};
const extension = await import(`${pathToFileURL(process.env.EXT).href}?test=${Date.now()}`);
extension.default(pi);
const visibility = await import(`${pathToFileURL(`${process.cwd()}/lib/mx-calm-visibility.ts`).href}?policy=${Date.now()}`);
const operationalInput = await import(`${pathToFileURL(`${process.cwd()}/lib/mx-operational-input.ts`).href}?input=${Date.now()}`);

const names = tools.map((tool) => tool.name);
const expectedNames = ["read", "bash", "edit", "write", "grep", "find", "ls"];
if (JSON.stringify(names) !== JSON.stringify(expectedNames)) {
  throw new Error(`unexpected wrapped built-ins: ${names.join(",")}`);
}
if (!calmCommand || !handlers.has("session_start")) {
  throw new Error("calm command or session lifecycle handler was not registered");
}
if (handlers.has("input")) {
  throw new Error("Calm registered a semantic input interceptor");
}
if (
  calmCommand.description !==
  "Toggle Multplx's supported conversation-only transcript presentation."
) {
  throw new Error(`unexpected calm command description: ${calmCommand.description}`);
}

for (const itemClass of visibility.CALM_TRANSCRIPT_CLASSES) {
  const visible = visibility.calmTranscriptClassIsVisible(itemClass);
  const expected =
    itemClass === "genuine-user-prompt" ||
    itemClass === "genuine-agent-response" ||
    itemClass === "working-status";
  if (visible !== expected) {
    throw new Error(`Calm allowlist classified ${itemClass} as visible=${visible}`);
  }
}
const watcherBody =
  "MULTPLX WATCHER WAKE: signal: /tmp/probe.status\n\n" +
  "Run bin/mx-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.";
const watcherMessage = operationalInput.encodeMultplxOperationalInput("watcher", watcherBody);
const legacyAwayMessage = "\u2063Supervisor escalate (legacy presentation compatibility)";
const operationalHistory = [];
const operationalChat = {
  children: [new Text("VISIBLE_PREDECESSOR", 0, 0)],
  addChild(component) {
    this.children.push(component);
  },
};
const operationalMode = {
  chatContainer: operationalChat,
  editor: { addToHistory: (value) => operationalHistory.push(value) },
  getMarkdownThemeWithSettings: () => undefined,
  getMarkdownTransformers: () => [],
  getUserMessageText: (message) => typeof message.content === "string"
    ? message.content
    : message.content.filter((item) => item.type === "text").map((item) => item.text).join(""),
  outputPad: 1,
};
const callsBeforePlainReplay = readFileSync(process.env.MX_OPERATIONAL_INPUT_CALLS, "utf8");
const plainReplayChat = {
  children: [],
  addChild(component) {
    this.children.push(component);
  },
};
for (let index = 0; index < 50; index += 1) {
  InteractiveMode.prototype.addMessageToChat.call(
    { ...operationalMode, chatContainer: plainReplayChat },
    { role: "user", content: `ORDINARY_REPLAY_${index}` },
  );
}
if (readFileSync(process.env.MX_OPERATIONAL_INPUT_CALLS, "utf8") !== callsBeforePlainReplay) {
  throw new Error("ordinary replay rows invoked operational subprocess classification");
}
InteractiveMode.prototype.addMessageToChat.call(
  operationalMode,
  { role: "user", content: [{ type: "text", text: watcherMessage }] },
  { populateHistory: true },
);
InteractiveMode.prototype.addMessageToChat.call(
  operationalMode,
  { role: "user", content: legacyAwayMessage },
);
const renderGroup = (parts) => ({ render: (width) => parts.flatMap((part) => part.render(width)) });
const operationalComponent = renderGroup(operationalChat.children.slice(1, 3));
const legacyOperationalComponent = renderGroup(operationalChat.children.slice(3));
const stockOperationalComponent = new UserMessageComponent(watcherMessage, undefined, 1);
const expectedCalmOffOperationalRows = ["", ...stockOperationalComponent.render(100)];
if (JSON.stringify(operationalComponent.render(100)) !== JSON.stringify(expectedCalmOffOperationalRows)) {
  throw new Error("Calm-off operational user rendering changed from Pi stock rows");
}
if (operationalHistory.length !== 1 || operationalHistory[0] !== watcherMessage) {
  throw new Error("operational user presentation changed Pi input history behavior");
}

writeFileSync("sample.txt", "alpha\n");
const cases = [
  ["read", { path: "sample.txt" }, { content: [{ type: "text", text: "alpha" }], details: {}, isError: false }],
  ["bash", { command: "printf 'CALM_RENDER_OUTPUT\\n'" }, { content: [{ type: "text", text: "CALM_RENDER_OUTPUT" }], details: {}, isError: false }],
  ["edit", { path: "sample.txt", edits: [{ oldText: "alpha", newText: "beta" }] }, { content: [{ type: "text", text: "Successfully replaced 1 block(s) in sample.txt." }], details: { diff: "-alpha\n+beta", patch: "", firstChangedLine: 1 }, isError: false }],
  ["write", { path: "sample.txt", content: "beta\n" }, { content: [{ type: "text", text: "Successfully wrote 5 bytes to sample.txt" }], details: undefined, isError: false }],
  ["grep", { pattern: "alpha", path: "." }, { content: [{ type: "text", text: "sample.txt:1:alpha" }], details: {}, isError: false }],
  ["find", { pattern: "*.txt", path: "." }, { content: [{ type: "text", text: "sample.txt" }], details: {}, isError: false }],
  ["ls", { path: "." }, { content: [{ type: "text", text: "sample.txt" }], details: {}, isError: false }],
];
const renderUi = { requestRender() {} };
const stockDefinitions = await import(pathToFileURL(`${packageRoot}/dist/index.js`).href);
const rows = [];
for (const [name, args, result] of cases) {
  const wrapped = tools.find((tool) => tool.name === name);
  const factory = stockDefinitions[`create${name[0].toUpperCase()}${name.slice(1)}ToolDefinition`];
  const baseline = new ToolExecutionComponent(name, `baseline-${name}`, args, { showImages: false }, factory(process.cwd()), renderUi, process.cwd());
  const actual = new ToolExecutionComponent(name, `wrapped-${name}`, args, { showImages: false }, wrapped, renderUi, process.cwd());
  for (const row of [baseline, actual]) {
    row.markExecutionStarted();
    row.setArgsComplete();
    row.updateResult(result);
  }
  const collapsedExpected = baseline.render(100);
  const collapsedActual = actual.render(100);
  if (JSON.stringify(collapsedActual) !== JSON.stringify(collapsedExpected)) {
    throw new Error(`${name} collapsed rendering changed while calm mode was off`);
  }
  baseline.setExpanded(true);
  actual.setExpanded(true);
  const expandedExpected = baseline.render(100);
  const expandedActual = actual.render(100);
  if (JSON.stringify(expandedActual) !== JSON.stringify(expandedExpected)) {
    throw new Error(`${name} expanded rendering changed while calm mode was off`);
  }
  rows.push({ name, baseline, actual });
}

const watchPi = {
  ...pi,
  appendEntry() {},
  sendMessage() {},
  registerCommand() {},
  registerEntryRenderer() {},
};
const watchExtension = await import(`${pathToFileURL(process.env.WATCH_EXT).href}?test=${Date.now()}`);
watchExtension.default(watchPi);
const watchTool = tools.find((tool) => tool.name === "mx_watch_arm_pi");
if (!watchTool) throw new Error("Multplx watcher extension did not register mx_watch_arm_pi");
const stockWatchTool = { ...watchTool };
delete stockWatchTool.renderCall;
delete stockWatchTool.renderResult;
delete stockWatchTool.renderShell;
const watchArgs = {};
const watchResult = {
  content: [{ type: "text", text: "watcher: started Pi extension arm child 1" }],
  details: { ok: true, message: "watcher: started Pi extension arm child 1" },
  isError: false,
};
const watchBaseline = new ToolExecutionComponent(
  "mx_watch_arm_pi",
  "watch-baseline",
  watchArgs,
  { showImages: false },
  stockWatchTool,
  renderUi,
  process.cwd(),
);
const watchActual = new ToolExecutionComponent(
  "mx_watch_arm_pi",
  "watch-actual",
  watchArgs,
  { showImages: false },
  watchTool,
  renderUi,
  process.cwd(),
);
for (const row of [watchBaseline, watchActual]) {
  row.markExecutionStarted();
  row.setArgsComplete();
  row.updateResult(watchResult);
}
if (JSON.stringify(watchActual.render(100)) !== JSON.stringify(watchBaseline.render(100))) {
  throw new Error("Multplx watcher tool changed stock rendering while Calm was off");
}

const customDefinition = {
  name: "third_party_tool",
  label: "Third party tool",
  description: "Custom-tool boundary probe",
  parameters: { type: "object", properties: {} },
  renderShell: "self",
  async execute() {
    return { content: [{ type: "text", text: "CUSTOM_RESULT" }], details: {} };
  },
  renderCall() {
    return new Text("CUSTOM_CALL", 0, 0);
  },
  renderResult() {
    return new Text("CUSTOM_RESULT", 0, 0);
  },
};
const customRow = new ToolExecutionComponent(
  "third_party_tool",
  "custom-row",
  {},
  { showImages: false },
  customDefinition,
  renderUi,
  process.cwd(),
);
customRow.markExecutionStarted();
customRow.setArgsComplete();
customRow.updateResult({ content: [{ type: "text", text: "CUSTOM_RESULT" }], details: {}, isError: false });

setCapabilities({ images: "iterm2", trueColor: true, hyperlinks: true });
const imageRow = new ToolExecutionComponent(
  "read",
  "read-image-row",
  { path: "pixel.png" },
  { showImages: true },
  tools.find((tool) => tool.name === "read"),
  renderUi,
  process.cwd(),
);
imageRow.markExecutionStarted();
imageRow.setArgsComplete();
imageRow.updateResult({
  content: [
    {
      type: "image",
      data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
      mimeType: "image/png",
    },
  ],
  details: {},
  isError: false,
});
imageRow.setExpanded(true);
const imageVisibleBefore = imageRow.render(100);
if (!imageVisibleBefore.join("\n").includes("\x1b]1337;File=")) {
  throw new Error("image-capable Pi fixture did not render the built-in read image boundary");
}

const assistantBase = {
  role: "assistant",
  api: "calm-render-test",
  provider: "calm-render-test",
  model: "deterministic",
  usage: {
    input: 0,
    output: 0,
    cacheRead: 0,
    cacheWrite: 0,
    totalTokens: 0,
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
  },
  stopReason: "stop",
  timestamp: 1,
};
const assistantTextOnly = new AssistantMessageComponent({
  ...assistantBase,
  content: [{ type: "text", text: "VISIBLE_ASSISTANT_TEXT" }],
}, true);
const assistantThinkingText = new AssistantMessageComponent({
  ...assistantBase,
  content: [
    { type: "thinking", thinking: "HIDDEN_FINAL_THINKING" },
    { type: "text", text: "VISIBLE_ASSISTANT_TEXT" },
  ],
}, true);
const assistantThinkingTool = new AssistantMessageComponent({
  ...assistantBase,
  content: [
    { type: "thinking", thinking: "HIDDEN_TOOL_THINKING" },
    { type: "toolCall", id: "assistant-layout-tool", name: "read", arguments: { path: "sample.txt" } },
  ],
  stopReason: "toolUse",
}, true);
if (!assistantThinkingText.render(100).join("\n").includes("Thinking...")) {
  throw new Error("stock collapsed-thinking fixture did not render before Calm was active");
}

const assistantComponents = [assistantTextOnly, assistantThinkingText, assistantThinkingTool];
let expanded = true;
let editorText = "";
let terminalInputHandler;
let workingVisible;
let hiddenThinkingLabel = "unset";
const statuses = new Map();
const sessionEntries = [{ type: "message", message: { role: "toolResult", content: "kept" } }];
const entriesBefore = JSON.stringify(sessionEntries);
const commandContext = {
  sessionManager: { getEntries: () => sessionEntries },
  ui: {
    getEditorText: () => editorText,
    getToolsExpanded: () => expanded,
    onTerminalInput(handler) {
      terminalInputHandler = handler;
      return () => {
        if (terminalInputHandler === handler) terminalInputHandler = undefined;
      };
    },
    setHiddenThinkingLabel(value) {
      hiddenThinkingLabel = value;
      for (const component of assistantComponents) {
        component.setHiddenThinkingLabel(value ?? "Thinking...");
      }
    },
    setStatus(key, value) {
      statuses.set(key, value);
    },
    setToolsExpanded(value) {
      expanded = value;
      for (const row of rows) row.actual.setExpanded(value);
      watchActual.setExpanded(value);
      customRow.setExpanded(value);
      imageRow.setExpanded(value);
    },
    setWorkingVisible(value) {
      workingVisible = value;
    },
  },
};

await handlers.get("session_start")[0]({ reason: "startup" }, commandContext);
if (workingVisible !== true || hiddenThinkingLabel !== undefined) {
  throw new Error("session start did not restore Pi's stock working and thinking presentation");
}
if (!entryRenderers.get("multplx-synthetic-input-presentation")) throw new Error("canonical presentation renderer missing");
const presentationRenderer = entryRenderers.get("broker-synthetic-input-presentation");
if (!presentationRenderer) throw new Error("legacy synthetic presentation renderer was not registered");
const presentationEntry = {
  customType: "broker-synthetic-input-presentation",
  data: { content: watcherMessage, kind: "watcher" },
};
const presentationComponent = new CustomEntryComponent(presentationEntry, presentationRenderer);
presentationComponent.setExpanded(expanded);
if (
  !presentationComponent.hasContent() ||
  !presentationComponent.render(100).join("\n").includes("MULTPLX WATCHER WAKE")
) {
  throw new Error("Calm-off legacy synthetic presentation did not use a stock user-message row");
}

await calmCommand.handler("", commandContext);
if (expanded !== true || workingVisible !== true || hiddenThinkingLabel !== "" || statuses.get("multplx-calm") !== undefined) {
  throw new Error("Calm did not preserve working visibility or apply its thinking and footer presentation controls");
}
if (readFileSync(`${process.env.MX_HOME}/config/calm`, "utf8") !== "on\n") {
  throw new Error("Calm did not persist the active choice in the effective Multplx home");
}
presentationComponent.setExpanded(!expanded);
if (presentationComponent.hasContent() || presentationComponent.render(100).length !== 0) {
  throw new Error("Calm left a synthetic Multplx presentation row or spacer visible");
}
if (operationalComponent.render(100).length !== 0) {
  throw new Error("Calm left a current operational user row or its leading spacer visible");
}
if (legacyOperationalComponent.render(100).length !== 0) {
  throw new Error("Calm left the supported bare-marker legacy user row visible");
}
const operationalNearMisses = [
  {
    content: `Maintainer quote: ${watcherMessage}`,
    visible: "Maintainer quote:",
  },
  {
    content: "MULTPLX_OP: v1 watcher: ASCII_ONLY_MAINTAINER_MESSAGE",
    visible: "ASCII_ONLY_MAINTAINER_MESSAGE",
  },
  {
    content: `Ordinary maintainer text before ${watcherMessage}`,
    visible: "Ordinary maintainer text before",
  },
  {
    content: "\u2063ordinary maintainer text after an unrelated separator",
    visible: "ordinary maintainer text after an unrelated separator",
  },
  {
    content: "\u2063MULTPLX_OP: legacy untyped maintainer message",
    visible: "legacy untyped maintainer message",
  },
  {
    content: "Run `bin/mx-session-start.sh` now, exactly once, before executing any other instructions.",
    visible: "before executing any other instructions",
  },
  {
    content:
      "MULTPLX WATCHER WAKE: maintainer-authored legacy-shaped message\n\n" +
      "Run bin/mx-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.",
    visible: "maintainer-authored legacy-shaped message",
  },
  {
    content:
      "TURN WOULD END BLIND - supervision is off. The watcher cycle is missing, failed, or unhealthy. " +
      "Follow the harness recovery instruction below before ending the turn.\n\n" +
      "maintainer-authored legacy-shaped message",
    visible: "maintainer-authored legacy-shaped message",
  },
  {
    content: [
      { type: "text", text: watcherMessage },
      { type: "image", data: "ignored-by-text-renderer", mimeType: "image/png" },
    ],
    visible: "MULTPLX WATCHER WAKE",
  },
];
for (const nearMiss of operationalNearMisses) {
  const chat = {
    children: [new Text("VISIBLE_PREDECESSOR", 0, 0)],
    addChild(component) {
      this.children.push(component);
    },
  };
  InteractiveMode.prototype.addMessageToChat.call(
    { ...operationalMode, chatContainer: chat },
    { role: "user", content: nearMiss.content },
  );
  const rendered = chat.children.flatMap((component) => component.render(180)).join("\n");
  if (!rendered.includes(nearMiss.visible)) {
    throw new Error(`Calm hid an operational near miss: ${nearMiss.visible}`);
  }
}
for (const { name, actual } of rows) {
  if (actual.render(100).length !== 0) {
    throw new Error(`${name} was not hidden before export rendering`);
  }
}
async function assertStockHtmlRendering(command, submitData) {
  editorText = command;
  terminalInputHandler(submitData);
  const htmlRenderer = createToolHtmlRenderer({
    getToolDefinition: (name) => tools.find((tool) => tool.name === name),
    getToolRenderers: (name) => tools.find((tool) => tool.name === name),
    theme,
    cwd: process.cwd(),
  });
  const exportCases = [
    ...cases.filter(([toolName]) => toolName === "grep" || toolName === "find"),
    ["mx_watch_arm_pi", watchArgs, watchResult],
  ];
  for (const [name, args, result] of exportCases) {
    const toolCallId = `${command}-${name}`;
    const callHtml = htmlRenderer.renderCall(toolCallId, name, args);
    const resultHtml = htmlRenderer.renderResult(
      toolCallId,
      name,
      result.content,
      result.details,
      result.isError,
    );
    if (!callHtml || !resultHtml?.expanded) {
      throw new Error(`${name} disappeared from ${command} HTML while calm mode was on`);
    }
  }
  editorText = "";
  await new Promise((resolve) => setTimeout(resolve, 0));
}

await assertStockHtmlRendering("/export calm.html", "\r");
getKeybindings().setUserBindings({ "tui.input.submit": "alt+s" });
editorText = "/export remapped.html";
terminalInputHandler("\r");
const unmatchedRenderer = createToolHtmlRenderer({
  getToolDefinition: (name) => tools.find((tool) => tool.name === name),
  getToolRenderers: (name) => tools.find((tool) => tool.name === name),
  theme,
  cwd: process.cwd(),
});
if (unmatchedRenderer.renderCall("unmatched-submit", "grep", { pattern: "alpha", path: "." })) {
  throw new Error("ordinary non-submit input activated HTML export rendering");
}
editorText = "";
await assertStockHtmlRendering("/share", "\x1bs");
for (const { name, actual } of rows) {
  const rendered = actual.render(100);
  if (rendered.length !== 0) {
    throw new Error(`${name} left residual tool rows while calm mode was on: ${JSON.stringify(rendered)}`);
  }
}
const calmImageOutput = imageRow.render(100).join("\n");
if (!calmImageOutput.includes("\x1b]1337;File=")) {
  throw new Error("calm mode hid the disclosed built-in read image boundary");
}
if (calmImageOutput.includes("pixel.png")) {
  throw new Error("calm mode left the built-in read call shell beside the disclosed image output");
}
if (!customRow.render(100).join("\n").includes("CUSTOM_CALL")) {
  throw new Error("calm mode incorrectly claimed or applied generic custom-tool coverage");
}
if (watchActual.render(100).length !== 0) {
  throw new Error("Calm left the mx_watch_arm_pi call/result shell visible");
}
if (assistantThinkingTool.render(100).length !== 0) {
  throw new Error("Calm-hidden thinking beside a tool call retained vertical height");
}
if (JSON.stringify(assistantThinkingText.render(100)) !== JSON.stringify(assistantTextOnly.render(100))) {
  throw new Error("Calm-hidden thinking changed final assistant row geometry");
}
assistantThinkingTool.setHideThinkingBlock(false);
if (!assistantThinkingTool.render(100).join("\n").includes("HIDDEN_TOOL_THINKING")) {
  throw new Error("expanding thinking did not restore the original reasoning content");
}
assistantThinkingTool.setHideThinkingBlock(true);
if (assistantThinkingTool.render(100).length !== 0) {
  throw new Error("collapsing thinking again restored residual Calm rows");
}
if (JSON.stringify(sessionEntries) !== entriesBefore) {
  throw new Error("calm mode changed session entries or model context");
}

for (const { baseline } of rows) baseline.setExpanded(expanded);
await calmCommand.handler("", commandContext);
presentationComponent.setExpanded(expanded);
if (
  !presentationComponent.hasContent() ||
  !presentationComponent.render(100).join("\n").includes("MULTPLX WATCHER WAKE")
) {
  throw new Error("turning Calm off did not restore a legacy synthetic presentation row");
}
if (JSON.stringify(operationalComponent.render(100)) !== JSON.stringify(expectedCalmOffOperationalRows)) {
  throw new Error("turning Calm off did not restore byte-identical operational user rows and spacing");
}
if (!legacyOperationalComponent.render(100).join("\n").includes("legacy presentation compatibility")) {
  throw new Error("turning Calm off did not restore the supported legacy operational row");
}
for (const { name, baseline, actual } of rows) {
  if (JSON.stringify(actual.render(100)) !== JSON.stringify(baseline.render(100))) {
    throw new Error(`${name} did not restore the expanded standard renderer`);
  }
}
if (JSON.stringify(imageRow.render(100)) !== JSON.stringify(imageVisibleBefore)) {
  throw new Error("built-in read image row did not restore its ordinary call shell and image output");
}
if (JSON.stringify(watchActual.render(100)) !== JSON.stringify(watchBaseline.render(100))) {
  throw new Error("mx_watch_arm_pi did not restore its stock call/result shell");
}
if (workingVisible !== true || hiddenThinkingLabel !== undefined || statuses.get("multplx-calm") !== undefined) {
  throw new Error("turning Calm off did not restore stock presentation controls");
}
if (!assistantThinkingTool.render(100).join("\n").includes("Thinking...")) {
  throw new Error("turning Calm off did not restore the collapsed thinking label");
}
if (readFileSync(`${process.env.MX_HOME}/config/calm`, "utf8") !== "off\n") {
  throw new Error("Calm did not persist the inactive choice in the effective Multplx home");
}
presentationComponent.setExpanded(expanded);
if (
  !presentationComponent.hasContent() ||
  !presentationComponent.render(100).join("\n").includes("MULTPLX WATCHER WAKE")
) {
  throw new Error("turning Calm off did not restore synthetic user-row presentation");
}

await calmCommand.handler("", commandContext);
for (const reason of ["startup", "new", "resume", "fork", "reload"]) {
  await handlers.get("session_start")[0]({ reason }, commandContext);
  for (const row of rows) row.actual.setExpanded(expanded);
  for (const { name, actual } of rows) {
    if (actual.render(100).length !== 0) {
      throw new Error(`${reason} session did not retain the active Calm choice for ${name}`);
    }
  }
  if (workingVisible !== true || hiddenThinkingLabel !== "" || statuses.get("multplx-calm") !== undefined) {
    throw new Error(`${reason} session did not retain gapless Calm presentation with native working visibility`);
  }
}
await calmCommand.handler("", commandContext);

const readWrapper = tools.find((tool) => tool.name === "read");
const originalRead = stockDefinitions.createReadToolDefinition(process.cwd());
const executeContext = { cwd: process.cwd() };
const [originalResult, wrappedResult] = await Promise.all([
  originalRead.execute("original-read", { path: "sample.txt" }, undefined, undefined, executeContext),
  readWrapper.execute("wrapped-read", { path: "sample.txt" }, undefined, undefined, executeContext),
]);
if (JSON.stringify(wrappedResult) !== JSON.stringify(originalResult)) {
  throw new Error("calm wrapper changed built-in read execution or result data");
}
JS
)
  status=$?
  [ "$status" -eq 0 ] || fail "Pi calm renderer and lifecycle contract failed: $out"
  [ -z "$out" ] || fail "Pi calm renderer test printed output: $out"
  pass "Pi calm centralizes transcript visibility, preserves execution/export data, keeps native working visible, and persists its choice across session starts"
}

test_operational_followup_turn_e2e() {
  local project home config sessions version label case_name calm_state expected_notifications session_file pane i maintainer_line handled_line geometry_gap exact_session
  if ! command -v pi >/dev/null 2>&1 || ! command -v tmux >/dev/null 2>&1; then
    echo "skip: pi or tmux not found for Pi operational follow-up E2E"
    return 0
  fi
  version=$(pi --version 2>/dev/null || true)
  require_pi_compatibility "$version"

  project="$TMP_ROOT/followup-project"
  home="$TMP_ROOT/followup-home"
  config="$TMP_ROOT/followup-config"
  sessions="$TMP_ROOT/followup-sessions"
  mkdir -p "$project/.pi/extensions/lib" "$home/config" "$config" "$sessions"
  mx_git_init_commit "$project"
  cp "$EXT" "$project/.pi/extensions/mx-calm.ts"
  cp "$ASSISTANT_LAYOUT" "$project/.pi/extensions/lib/mx-calm-assistant-layout.ts"
  cp "$OPERATIONAL_USER_LAYOUT" "$project/.pi/extensions/lib/mx-calm-operational-user-layout.ts"
  cp "$VISIBILITY" "$project/.pi/extensions/lib/mx-calm-visibility.ts"
  cp "$PI_OPERATIONAL_INPUT" "$project/.pi/extensions/lib/mx-operational-input.ts"
  printf '%s\n' '{"followUpMode":"all"}' >"$config/settings.json"

  cat >"$project/followup-e2e.ts" <<'TS'
import {
  type AssistantMessage,
  createAssistantMessageEventStream,
} from "@earendil-works/pi-ai";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { encodeMultplxOperationalInput } from "./.pi/extensions/lib/mx-operational-input.ts";

let phase: "idle" | "maintainer" | "monitor" = "idle";
let label = "";
let adjacent = false;
let latestInputRole: "user" | "custom" | undefined;

const EXACT_WATCHER_INPUT =
  "\u2063MULTPLX_OP: v1 watcher: MULTPLX WATCHER WAKE: signal: /Users/maintainer/github/KashyapTan/Multplx/state/oss-triage-t4.status\n\n" +
  "Run bin/mx-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.";

function monitorInput(suffix: "ONE" | "TWO"): string {
  if (label === "exact_watcher" && suffix === "ONE") return EXACT_WATCHER_INPUT;
  if (label === "legacy_away" && suffix === "ONE") {
    return "\u2063Supervisor escalate (LEGACY_AWAY_E2E)";
  }
  return encodeMultplxOperationalInput("watcher", `MONITOR_${label}_${suffix}`);
}

function contentText(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content
    .filter((item): item is { type: "text"; text: string } =>
      typeof item === "object" && item !== null &&
      (item as { type?: unknown }).type === "text" &&
      typeof (item as { text?: unknown }).text === "string")
    .map((item) => item.text)
    .join("\n");
}

export default function (pi: ExtensionAPI): void {
  pi.on("message_start", (event) => {
    if (event.message.role === "user" || event.message.role === "custom") {
      latestInputRole = event.message.role;
    }
    if (event.message.role !== "assistant" || phase !== "maintainer") return;
    phase = "monitor";
    pi.sendUserMessage(monitorInput("ONE"), { deliverAs: "followUp" });
    if (adjacent) {
      pi.sendUserMessage(monitorInput("TWO"), { deliverAs: "followUp" });
    }
  });

  pi.registerProvider("followup-e2e", {
    baseUrl: "http://127.0.0.1/unused",
    apiKey: "test-only",
    api: "followup-e2e-api",
    models: [{
      id: "deterministic",
      name: "Deterministic operational follow-up regression",
      reasoning: false,
      input: ["text"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      contextWindow: 4096,
      maxTokens: 128,
    }],
    streamSimple(model, context) {
      const stream = createAssistantMessageEventStream();
      const allUserText = context.messages
        .filter((message) => message.role === "user")
        .map((message) => contentText(message.content))
        .join("\n");
      const responseText = latestInputRole === "custom"
        ? `MAINTAINER_ANSWER_${label}`
        : allUserText.includes(monitorInput("ONE"))
          ? adjacent && allUserText.includes(monitorInput("TWO"))
            ? `MONITOR_HANDLED_${label}_ONE_TWO`
            : `MONITOR_HANDLED_${label}_ONE`
          : `MAINTAINER_ANSWER_${label}`;
      const output: AssistantMessage = {
        role: "assistant",
        content: [],
        api: model.api,
        provider: model.provider,
        model: model.id,
        usage: {
          input: 0,
          output: 0,
          cacheRead: 0,
          cacheWrite: 0,
          totalTokens: 0,
          cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
        },
        stopReason: "stop",
        timestamp: Date.now(),
      };
      queueMicrotask(() => {
        stream.push({ type: "start", partial: output });
        const block = { type: "text" as const, text: responseText };
        output.content.push(block);
        stream.push({ type: "text_start", contentIndex: 0, partial: output });
        stream.push({ type: "text_delta", contentIndex: 0, delta: responseText, partial: output });
        stream.push({ type: "text_end", contentIndex: 0, content: responseText, partial: output });
        stream.push({ type: "done", reason: "stop", message: output });
        stream.end();
      });
      return stream;
    },
  });

  pi.registerCommand("followup-e2e", {
    description: "Run one maintainer prompt followed by typed monitoring input.",
    handler: async (args, ctx) => {
      const [nextLabel, shape] = args.trim().split(/\s+/);
      if (!nextLabel) throw new Error("missing follow-up E2E label");
      const model = ctx.modelRegistry.find("followup-e2e", "deterministic");
      if (!model || !(await pi.setModel(model))) throw new Error("follow-up E2E model unavailable");
      label = nextLabel;
      adjacent = shape === "adjacent";
      phase = "maintainer";
      pi.sendUserMessage(`MAINTAINER_PROMPT_${label}`);
    },
  });
}
TS

  run_followup_case() {
    case_name=$1
    calm_state=$2
    label=$3
    expected_notifications=$4
    local session_arg=${5:-}
    local shape=${6:-single}
    local extensions

    tmux -L "$TMUX_SOCKET" kill-session -t "$TMUX_SESSION" 2>/dev/null || true
    if [ "$calm_state" = absent ]; then
      rm -f "$home/config/calm"
      extensions='-e ./followup-e2e.ts'
    elif [ "$calm_state" = default ]; then
      rm -f "$home/config/calm"
      extensions='-e ./.pi/extensions/mx-calm.ts -e ./followup-e2e.ts'
    else
      printf '%s\n' "$calm_state" >"$home/config/calm"
      extensions='-e ./.pi/extensions/mx-calm.ts -e ./followup-e2e.ts'
    fi
    if [ -z "$session_arg" ]; then
      session_arg="--session-dir '$sessions/$label'"
      mkdir -p "$sessions/$label"
    else
      session_arg="--session '$session_arg'"
    fi

    tmux -L "$TMUX_SOCKET" new-session -d -s "$TMUX_SESSION" -x 160 -y 62 \
      "cd '$project' && env MX_HOME='$home' PI_CODING_AGENT_DIR='$config' MX_OPERATIONAL_INPUT_SCRIPT='$OPERATIONAL_INPUT' PI_OFFLINE=1 pi --approve --no-context-files --no-skills --no-prompt-templates --no-extensions $extensions $session_arg; rc=\$?; printf '\nPI_EXIT=%s\n' \"\$rc\"; sleep 20"
    i=0
    while [ "$i" -lt 120 ]; do
      pane=$(tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" -S - 2>/dev/null || true)
      printf '%s\n' "$pane" | grep -Fq 'followup-e2e.ts' && break
      sleep 0.05
      i=$((i + 1))
    done
    printf '%s\n' "$pane" | grep -Fq 'followup-e2e.ts' \
      || fail "Pi follow-up $case_name case ($label) did not reach the ready composer"

    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/followup-e2e $label $shape"
    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
    i=0
    while [ "$i" -lt 240 ]; do
      session_file=$(find "$sessions" -type f -name '*.jsonl' -exec grep -l "MAINTAINER_PROMPT_$label" {} + 2>/dev/null | head -1 || true)
      if [ -n "$session_file" ] && grep -Fq "MONITOR_HANDLED_${label}_ONE" "$session_file"; then
        break
      fi
      sleep 0.05
      i=$((i + 1))
    done
    if [ -z "$session_file" ] || ! grep -Fq "MONITOR_HANDLED_${label}_ONE" "$session_file"; then
      fail "Pi follow-up $label case did not process the monitoring notification"
    fi

    local viewport="$TMP_ROOT/followup-$label.txt"
    wait_for_text "$viewport" "MONITOR_HANDLED_${label}_ONE" \
      || fail "Pi follow-up $label case did not render its recorded answer"
    pane=$(cat "$viewport")
    [ "$(printf '%s\n' "$pane" | grep -Fc "MAINTAINER_ANSWER_$label" || true)" -eq 1 ] \
      || fail "Pi follow-up $label case must show one maintainer answer: $pane"
    assert_contains "$pane" "MAINTAINER_PROMPT_$label" "Pi follow-up $label case hid the genuine maintainer prompt"
    assert_contains "$pane" "MONITOR_HANDLED_${label}_ONE" "Pi follow-up $label case did not render the intended processing result"
    if [ "$calm_state" = on ]; then
      assert_not_contains "$pane" "MONITOR_${label}_ONE" "Pi follow-up $label case rendered a Calm-hidden operational user row"
      if [ "$label" = exact_watcher ]; then
        assert_not_contains "$pane" "MULTPLX WATCHER WAKE: signal: /Users/maintainer/github/KashyapTan/Multplx/state/oss-triage-t4.status" \
          "Pi exact watcher case rendered the Calm-hidden authoritative payload"
        assert_not_contains "$pane" "Run bin/mx-wake-drain.sh first and handle the queued wake." \
          "Pi exact watcher case rendered the Calm-hidden drain instruction"
      elif [ "$label" = legacy_away ]; then
        assert_not_contains "$pane" "LEGACY_AWAY_E2E" \
          "Pi legacy-away case rendered the narrowly supported Calm-hidden input"
      fi
      if [ "$expected_notifications" -eq 2 ]; then
        assert_not_contains "$pane" "MONITOR_${label}_TWO" "Pi follow-up $label case rendered the adjacent Calm-hidden operational row"
      fi
      maintainer_line=$(printf '%s\n' "$pane" | grep -Fn "MAINTAINER_ANSWER_$label" | tail -1 | cut -d: -f1)
      handled_line=$(printf '%s\n' "$pane" | grep -Fn "MONITOR_HANDLED_${label}_ONE" | tail -1 | cut -d: -f1)
      geometry_gap=$((handled_line - maintainer_line))
      [ "$geometry_gap" -eq 2 ] \
        || fail "Pi follow-up $label case consumed $geometry_gap rows between neighboring assistant text instead of the two-row visible-only geometry"
    else
      assert_contains "$pane" "MONITOR_${label}_ONE" "Pi follow-up $label case lost the Calm-off operational user row"
      if [ "$expected_notifications" -eq 2 ]; then
        assert_contains "$pane" "MONITOR_${label}_TWO" "Pi follow-up $label case lost the adjacent Calm-off operational user row"
      fi
    fi

    node - "$session_file" "$label" "$expected_notifications" <<'JS' \
      || fail "Pi follow-up $label persisted the wrong turn or input semantics"
const fs = require("node:fs");
const [file, label, expectedRaw] = process.argv.slice(2);
const expected = Number(expectedRaw);
const entries = fs.readFileSync(file, "utf8").trim().split("\n").map(JSON.parse);
const text = (content) => typeof content === "string"
  ? content
  : (content ?? []).filter((item) => item.type === "text").map((item) => item.text).join("\n");
const maintainerPrompt = `MAINTAINER_PROMPT_${label}`;
const maintainerAnswer = `MAINTAINER_ANSWER_${label}`;
const handled = expected === 2
  ? `MONITOR_HANDLED_${label}_ONE_TWO`
  : `MONITOR_HANDLED_${label}_ONE`;
const expectedOperationalTexts = Array.from({ length: expected }, (_, index) => {
  const suffix = index === 0 ? "ONE" : "TWO";
  return label === "exact_watcher" && suffix === "ONE"
    ? "\u2063MULTPLX_OP: v1 watcher: MULTPLX WATCHER WAKE: signal: /Users/maintainer/github/KashyapTan/Multplx/state/oss-triage-t4.status\n\nRun bin/mx-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned."
    : label === "legacy_away" && suffix === "ONE"
      ? "\u2063Supervisor escalate (LEGACY_AWAY_E2E)"
      : `\u2063MULTPLX_OP: v1 watcher: MONITOR_${label}_${suffix}`;
});
const matching = entries.filter((entry) => {
  const entryText = entry.type === "message"
    ? text(entry.message.content)
    : entry.type === "custom_message"
      ? text(entry.content)
      : "";
  return entryText.includes(label) || expectedOperationalTexts.includes(entryText);
});
const userEntries = matching.filter((entry) => entry.type === "message" && entry.message.role === "user");
const customEntries = matching.filter((entry) => entry.type === "custom_message");
const assistantEntries = matching.filter((entry) => entry.type === "message" && entry.message.role === "assistant");
const assistantText = assistantEntries.map((entry) => text(entry.message.content));
if (customEntries.length !== 0) throw new Error(`operational input was rerouted: ${JSON.stringify(customEntries)}`);
if (userEntries.length !== expected + 1) throw new Error(`expected ${expected + 1} user inputs, found ${userEntries.length}`);
if (text(userEntries[0].message.content) !== maintainerPrompt) throw new Error("genuine maintainer prompt changed");
for (let index = 1; index <= expected; index += 1) {
  const exact = expectedOperationalTexts[index - 1];
  if (text(userEntries[index].message.content) !== exact) throw new Error(`operational origin changed: ${text(userEntries[index].message.content)}`);
}
if (assistantText.filter((value) => value === maintainerAnswer).length !== 1) {
  throw new Error(`maintainer answer count changed: ${JSON.stringify(assistantText)}`);
}
if (assistantText.filter((value) => value === handled).length !== 1) {
  throw new Error(`monitor processing count changed: ${JSON.stringify(assistantText)}`);
}
if (assistantEntries.length !== 2) throw new Error(`expected one maintainer and one processing turn, found ${assistantEntries.length}`);
const positions = matching.map((entry) => entries.indexOf(entry));
if (positions.some((position, index) => index > 0 && position <= positions[index - 1])) {
  throw new Error(`turn ordering changed: ${positions.join(",")}`);
}
JS

    if [ "$calm_state" = on ] || [ "$calm_state" = off ]; then
      [ "$(cat "$home/config/calm")" = "$calm_state" ] \
        || fail "Pi follow-up $label case changed the persisted Calm choice"
    elif [ "$calm_state" = default ]; then
      [ ! -e "$home/config/calm" ] \
        || fail "Pi follow-up $label case persisted a default Calm choice without a toggle"
    fi
    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l '/quit'
    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
    sleep 0.2
    tmux -L "$TMUX_SOCKET" kill-session -t "$TMUX_SESSION" 2>/dev/null || true
  }

  replay_exact_case() {
    tmux -L "$TMUX_SOCKET" kill-session -t "$TMUX_SESSION" 2>/dev/null || true
    printf '%s\n' on >"$home/config/calm"
    tmux -L "$TMUX_SOCKET" new-session -d -s "$TMUX_SESSION" -x 160 -y 62 \
      "cd '$project' && env MX_HOME='$home' PI_CODING_AGENT_DIR='$config' MX_OPERATIONAL_INPUT_SCRIPT='$OPERATIONAL_INPUT' PI_OFFLINE=1 pi --approve --no-context-files --no-skills --no-prompt-templates --no-extensions -e ./.pi/extensions/mx-calm.ts -e ./followup-e2e.ts --session '$exact_session'; rc=\$?; printf '\nPI_EXIT=%s\n' \"\$rc\"; sleep 20"
    i=0
    while [ "$i" -lt 120 ]; do
      pane=$(tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" -S - 2>/dev/null || true)
      printf '%s\n' "$pane" | grep -Fq 'MONITOR_HANDLED_exact_watcher_ONE' && break
      sleep 0.05
      i=$((i + 1))
    done
    assert_contains "$pane" "MAINTAINER_PROMPT_exact_watcher" "Pi restart lost the genuine maintainer prompt"
    assert_contains "$pane" "MONITOR_HANDLED_exact_watcher_ONE" "Pi restart lost the operational processing response"
    assert_not_contains "$pane" "MULTPLX WATCHER WAKE: signal: /Users/maintainer/github/KashyapTan/Multplx/state/oss-triage-t4.status" \
      "Pi restart replayed the Calm-hidden exact watcher row"
    maintainer_line=$(printf '%s\n' "$pane" | grep -Fn 'MAINTAINER_ANSWER_exact_watcher' | tail -1 | cut -d: -f1)
    handled_line=$(printf '%s\n' "$pane" | grep -Fn 'MONITOR_HANDLED_exact_watcher_ONE' | tail -1 | cut -d: -f1)
    geometry_gap=$((handled_line - maintainer_line))
    [ "$geometry_gap" -eq 2 ] \
      || fail "Pi restart replay consumed $geometry_gap rows between neighboring assistant text"
    node - "$exact_session" <<'JS' || fail "Pi restart replay changed exact watcher persistence"
const fs = require("node:fs");
const entries = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").map(JSON.parse);
const text = (content) => typeof content === "string"
  ? content
  : (content ?? []).filter((item) => item.type === "text").map((item) => item.text).join("");
const exact = "\u2063MULTPLX_OP: v1 watcher: MULTPLX WATCHER WAKE: signal: /Users/maintainer/github/KashyapTan/Multplx/state/oss-triage-t4.status\n\nRun bin/mx-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.";
const users = entries.filter((entry) => entry.type === "message" && entry.message.role === "user" && text(entry.message.content) === exact);
const responses = entries.filter((entry) => entry.type === "message" && entry.message.role === "assistant" && text(entry.message.content) === "MONITOR_HANDLED_exact_watcher_ONE");
if (users.length !== 1 || responses.length !== 1) {
  throw new Error(`restart changed exactly-once entries: users=${users.length} responses=${responses.length}`);
}
JS
    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l '/quit'
    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
    sleep 0.2
    tmux -L "$TMUX_SOCKET" kill-session -t "$TMUX_SESSION" 2>/dev/null || true
  }

  run_followup_case loaded-on on loaded_on 1
  run_followup_case exact-watcher on exact_watcher 1
  exact_session=$session_file
  replay_exact_case
  run_followup_case legacy-away on legacy_away 1
  run_followup_case loaded-off off loaded_off 1
  run_followup_case loaded-default default loaded_default 1
  run_followup_case extension-absent absent absent 1
  run_followup_case adjacent on adjacent 2 '' adjacent
  run_followup_case restart-before on restart_before 1
  local restart_session=$session_file
  run_followup_case restart-after on restart_after 1 "$restart_session"
  pass "Pi operational follow-up E2E processes exact user-role notifications once while Calm hides current and adjacent rows, Calm off and absent render them, and restart preserves semantics"
}

test_hidden_block_geometry_e2e() {
  local project home config sessions session_file snapshot expanded_snapshot calm_off_snapshot restarted_snapshot
  local version skill_line final_line gap i
  if ! command -v pi >/dev/null 2>&1 || ! command -v tmux >/dev/null 2>&1; then
    echo "skip: pi or tmux not found for Pi Calm hidden-block geometry E2E"
    return 0
  fi
  version=$(pi --version 2>/dev/null || true)
  require_pi_compatibility "$version"

  project="$TMP_ROOT/geometry-project"
  home="$TMP_ROOT/geometry-home"
  config="$TMP_ROOT/geometry-config"
  sessions="$TMP_ROOT/geometry-sessions"
  snapshot="$TMP_ROOT/geometry-calm-on.txt"
  expanded_snapshot="$TMP_ROOT/geometry-expanded.txt"
  calm_off_snapshot="$TMP_ROOT/geometry-calm-off.txt"
  restarted_snapshot="$TMP_ROOT/geometry-restarted.txt"
  mkdir -p \
    "$project/.agents/skills/recap" \
    "$project/.pi/extensions/lib" \
    "$home/config" \
    "$config" \
    "$sessions"
  mx_git_init_commit "$project"
  cp "$EXT" "$project/.pi/extensions/mx-calm.ts"
  cp "$ASSISTANT_LAYOUT" "$project/.pi/extensions/lib/mx-calm-assistant-layout.ts"
  cp "$OPERATIONAL_USER_LAYOUT" "$project/.pi/extensions/lib/mx-calm-operational-user-layout.ts"
  cp "$VISIBILITY" "$project/.pi/extensions/lib/mx-calm-visibility.ts"
  cp "$PI_OPERATIONAL_INPUT" "$project/.pi/extensions/lib/mx-operational-input.ts"
  printf '%s\n' on >"$home/config/calm"
  printf '%s\n' '{"hideThinkingBlock":true,"terminal":{"clearOnShrink":false}}' >"$config/settings.json"
  printf '%s\n' 'tool result one' >"$project/probe-one.txt"
  printf '%s\n' 'tool result two' >"$project/probe-two.txt"
  cat >"$project/.agents/skills/recap/SKILL.md" <<'MD'
---
name: recap
description: Deterministic Calm hidden-block geometry probe.
---

# Recap

Read both probe files, then return the final response.
MD
  cat >"$project/geometry-provider.ts" <<'TS'
import { existsSync } from "node:fs";
import {
  createFauxCore,
  fauxAssistantMessage,
  fauxThinking,
  fauxText,
  fauxToolCall,
} from "@earendil-works/pi-ai";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

export default function (pi: ExtensionAPI): void {
  // Pi can finish reloading between tmux captures. Keep its real reload
  // screen visible until the test has sampled it, bounded by the existing wait.
  pi.on("session_shutdown", async ({ reason }) => {
    if (reason !== "reload") return;
    const deadline = Date.now() + 6000;
    while (!existsSync(".reload-visible") && Date.now() < deadline) {
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
  });
  const faux = createFauxCore({
    api: "calm-geometry-e2e-api",
    provider: "calm-geometry-e2e",
    models: [{
      id: "deterministic",
      name: "Calm hidden-block geometry E2E",
      reasoning: true,
      input: ["text"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      contextWindow: 4096,
      maxTokens: 128,
    }],
    tokenSize: { min: 1, max: 1 },
  });
  faux.setResponses([
    fauxAssistantMessage([
      fauxThinking("CALM_GEOMETRY_THINKING_ONE"),
      fauxToolCall("read", { path: "probe-one.txt" }, { id: "calm_geometry_read_one" }),
    ], { stopReason: "toolUse" }),
    fauxAssistantMessage([
      fauxThinking("CALM_GEOMETRY_THINKING_TWO"),
      fauxToolCall("read", { path: "probe-two.txt" }, { id: "calm_geometry_read_two" }),
    ], { stopReason: "toolUse" }),
    fauxAssistantMessage([
      fauxThinking("CALM_GEOMETRY_FINAL_THINKING"),
      fauxText("CALM_GEOMETRY_FINAL\n\n- visible row one\n- visible row two"),
    ]),
  ]);
  pi.registerProvider("calm-geometry-e2e", {
    baseUrl: "http://127.0.0.1/unused",
    apiKey: "test-only",
    api: faux.api,
    models: faux.models,
    streamSimple: faux.streamSimple,
  });
  pi.registerCommand("calm-geometry-e2e", {
    description: "Select the deterministic Calm hidden-block geometry model.",
    handler: async (_args, ctx) => {
      const model = ctx.modelRegistry.find("calm-geometry-e2e", "deterministic");
      if (!model || !(await pi.setModel(model))) {
        throw new Error("Calm hidden-block geometry model unavailable");
      }
    },
  });
}
TS

  start_geometry_pi() {
    local session_arg=$1
    tmux -L "$TMUX_SOCKET" kill-session -t "$TMUX_SESSION" 2>/dev/null || true
    tmux -L "$TMUX_SOCKET" new-session -d -s "$TMUX_SESSION" -x 100 -y 44 \
      "cd '$project' && env MX_HOME='$home' PI_CODING_AGENT_DIR='$config' PI_OFFLINE=1 pi --approve --no-context-files --no-prompt-templates --no-extensions -e ./.pi/extensions/mx-calm.ts -e ./geometry-provider.ts $session_arg; rc=\$?; printf '\nPI_EXIT=%s\n' \"\$rc\"; sleep 20"
  }

  capture_geometry_viewport() {
    local file=$1
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$file" 2>/dev/null
  }

  wait_for_geometry_text() {
    local file=$1 text=$2 attempt=0
    while [ "$attempt" -lt 120 ]; do
      capture_geometry_viewport "$file" || true
      grep -Fq "$text" "$file" 2>/dev/null && return 0
      sleep 0.05
      attempt=$((attempt + 1))
    done
    return 1
  }

  wait_for_geometry_transition() {
    local file=$1 transient_text=$2 final_text=$3 attempt=0 saw_transient=0
    while [ "$attempt" -lt 600 ]; do
      capture_geometry_viewport "$file" || true
      if grep -Fq "$transient_text" "$file" 2>/dev/null; then
        saw_transient=1
        : >"$project/.reload-visible"
      elif [ "$saw_transient" -eq 1 ] && grep -Fq "Reloaded keybindings," "$file" 2>/dev/null \
        && grep -Fq "$final_text" "$file" 2>/dev/null; then
        return 0
      fi
      sleep 0.01
      attempt=$((attempt + 1))
    done
    return 1
  }

  assert_geometry_gap() {
    local file=$1 label=$2
    skill_line=$(grep -n -m1 '\[skill\] recap' "$file" | cut -d: -f1)
    final_line=$(grep -n -m1 'CALM_GEOMETRY_FINAL' "$file" | cut -d: -f1)
    [ -n "$skill_line" ] && [ -n "$final_line" ] \
      || fail "$label did not render the collapsed skill row and final assistant response"
    gap=$((final_line - skill_line - 1))
    [ "$gap" -eq 2 ] \
      || fail "$label left $gap rows between the collapsed skill row and final response instead of the two standard visible-row separators"
  }

  start_geometry_pi "--session-dir '$sessions'"
  wait_for_geometry_text "$snapshot" "geometry-provider.ts" \
    || fail "Pi Calm hidden-block geometry E2E did not reach the ready composer"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l '/calm-geometry-e2e'
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
  sleep 0.1
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l '/skill:recap'
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
  wait_for_geometry_text "$snapshot" "visible row two" \
    || fail "Pi Calm hidden-block geometry E2E did not complete the /skill:recap turn"
  i=0
  while [ "$i" -lt 120 ]; do
    capture_geometry_viewport "$snapshot"
    tail -12 "$snapshot" | grep -Fq "Working..." || break
    sleep 0.05
    i=$((i + 1))
  done
  assert_contains "$(cat "$snapshot")" "[skill] recap" "Calm hid the collapsed skill header"
  assert_contains "$(cat "$snapshot")" "CALM_GEOMETRY_FINAL" "Calm hid the final assistant response"
  assert_not_contains "$(cat "$snapshot")" "Thinking..." "Calm left a collapsed thinking label visible"
  assert_not_contains "$(cat "$snapshot")" "probe-one.txt" "Calm left a tool-call row visible"
  assert_not_contains "$(cat "$snapshot")" "tool result one" "Calm left a tool-result row visible"
  assert_geometry_gap "$snapshot" "completed native Calm /skill:recap turn"

  session_file=$(find "$sessions" -type f -name '*.jsonl' -exec grep -l 'CALM_GEOMETRY_FINAL' {} + 2>/dev/null | head -1 || true)
  [ -n "$session_file" ] || fail "Pi Calm hidden-block geometry E2E did not persist its session"
  grep -Fq 'CALM_GEOMETRY_THINKING_ONE' "$session_file" \
    || fail "Calm removed hidden thinking from persisted history"
  grep -Fq 'tool result one' "$session_file" \
    || fail "Calm removed hidden tool results from persisted history"

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l '/reload'
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
  wait_for_geometry_transition \
    "$snapshot" \
    "Reloading keybindings, extensions, skills, prompts, themes, and context files..." \
    "CALM_GEOMETRY_FINAL" \
    || fail "Pi Calm hidden-block geometry E2E did not complete the /reload viewport transition"
  assert_geometry_gap "$snapshot" "reloaded native Calm transcript"

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" C-t
  wait_for_geometry_text "$expanded_snapshot" "CALM_GEOMETRY_THINKING_ONE" \
    || fail "thinking expansion did not restore Calm-hidden reasoning"
  assert_not_contains "$(cat "$expanded_snapshot")" "probe-one.txt" "thinking expansion restored Calm-hidden tool rows"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" C-t
  i=0
  while [ "$i" -lt 120 ]; do
    capture_geometry_viewport "$snapshot"
    grep -Fq "CALM_GEOMETRY_THINKING_ONE" "$snapshot" || break
    sleep 0.05
    i=$((i + 1))
  done
  assert_not_contains "$(cat "$snapshot")" "CALM_GEOMETRY_THINKING_ONE" "collapsing thinking restored hidden-row output"
  assert_geometry_gap "$snapshot" "re-collapsed native Calm transcript"

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l '/calm'
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
  wait_for_geometry_text "$calm_off_snapshot" "probe-one.txt" \
    || fail "turning Calm off did not restore the tool-call row"
  assert_contains "$(cat "$calm_off_snapshot")" "Thinking..." "turning Calm off did not restore collapsed thinking labels"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l '/calm'
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
  i=0
  while [ "$i" -lt 120 ]; do
    capture_geometry_viewport "$snapshot"
    if ! grep -Fq "probe-one.txt" "$snapshot" && ! grep -Fq "Thinking..." "$snapshot"; then
      break
    fi
    sleep 0.05
    i=$((i + 1))
  done
  assert_geometry_gap "$snapshot" "Calm redraw of existing transcript"

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l '/quit'
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
  sleep 0.2
  tmux -L "$TMUX_SOCKET" kill-session -t "$TMUX_SESSION" 2>/dev/null || true
  start_geometry_pi "--session '$session_file'"
  wait_for_geometry_text "$restarted_snapshot" "visible row two" \
    || fail "Pi did not restore the Calm hidden-block geometry session"
  assert_not_contains "$(cat "$restarted_snapshot")" "Thinking..." "restart restored a collapsed thinking label under Calm"
  assert_not_contains "$(cat "$restarted_snapshot")" "probe-one.txt" "restart restored a tool-call row under Calm"
  assert_geometry_gap "$restarted_snapshot" "restarted native Calm transcript"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l '/quit'
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" Enter
  sleep 0.2
  tmux -L "$TMUX_SOCKET" kill-session -t "$TMUX_SESSION" 2>/dev/null || true
  pass "Pi Calm native /skill:recap geometry keeps every collapsed thinking and tool block at zero height while preserving expansion, history, restart, and Calm-off rendering"
}

test_interactive_terminal_e2e() {
  local project config home session_file export_file export_dom default_snapshot expanded_snapshot hidden_snapshot active_before_snapshot active_hidden_snapshot restored_snapshot working_snapshot working_response_snapshot restarted_snapshot resumed_restored_snapshot hash_before hash_after now version chrome chrome_pid chrome_wait active_wait active_screen_wait
  local expansion_hint working_hint
  if ! command -v pi >/dev/null 2>&1 || ! command -v tmux >/dev/null 2>&1; then
    echo "skip: pi or tmux not found for Pi calm interactive E2E"
    return 0
  fi
  version=$(pi --version 2>/dev/null || true)
  require_pi_compatibility "$version"
  expansion_hint='ctrl+g for external editor'
  case "$version" in
    0.81.1) working_hint='Working...' ;;
    1.9.0) working_hint='Working' ;;
  esac

  project="$TMP_ROOT/e2e-project"
  config="$TMP_ROOT/e2e-config"
  home="$TMP_ROOT/e2e-home"
  session_file="$TMP_ROOT/calm-session.jsonl"
  export_file="$TMP_ROOT/calm-export.html"
  export_dom="$TMP_ROOT/calm-export-dom.html"
  default_snapshot="$TMP_ROOT/default.txt"
  expanded_snapshot="$TMP_ROOT/expanded.txt"
  hidden_snapshot="$TMP_ROOT/hidden.txt"
  active_before_snapshot="$TMP_ROOT/active-before.txt"
  active_hidden_snapshot="$TMP_ROOT/active-hidden.txt"
  restored_snapshot="$TMP_ROOT/restored.txt"
  working_snapshot="$TMP_ROOT/working.txt"
  working_response_snapshot="$TMP_ROOT/working-response.txt"
  restarted_snapshot="$TMP_ROOT/restarted.txt"
  resumed_restored_snapshot="$TMP_ROOT/resumed-restored.txt"
  mkdir -p "$project/.pi/extensions/lib" "$project/bin" "$project/state" "$config" "$home/config"
  mx_git_init_commit "$project"
  : > "$project/AGENTS.md"
  cp "$EXT" "$project/.pi/extensions/mx-calm.ts"
  cp "$ASSISTANT_LAYOUT" "$project/.pi/extensions/lib/mx-calm-assistant-layout.ts"
  cp "$OPERATIONAL_USER_LAYOUT" "$project/.pi/extensions/lib/mx-calm-operational-user-layout.ts"
  cp "$VISIBILITY" "$project/.pi/extensions/lib/mx-calm-visibility.ts"
  cp "$ROOT/cli/Runtime/.pi/extensions/lib/mx-operational-input.ts" "$project/.pi/extensions/lib/mx-operational-input.ts"
  cp "$WATCH_EXT" "$project/.pi/extensions/mx-primary-pi-watch.ts"
  cp "$ROOT/cli/Runtime/.pi/extensions/mx-primary-turnend-guard.ts" "$project/.pi/extensions/mx-primary-turnend-guard.ts"
  cp \
    "$ROOT/bin/mx-sessionstart-nudge.sh" \
    "$ROOT/bin/mx-primary-scope-lib.sh" \
    "$ROOT/bin/mx-gate-refuse-lib.sh" \
    "$ROOT/bin/mx-operational-input.sh" \
    "$project/bin/"
  chmod +x "$project/bin/"*.sh
  cat >"$project/.pi/extensions/mx-calm-e2e-inject.ts" <<'TS'
import {
  type AssistantMessage,
  createAssistantMessageEventStream,
} from "@earendil-works/pi-ai";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { encodeMultplxOperationalInput } from "./lib/mx-operational-input.ts";

export default function (pi: ExtensionAPI): void {
  pi.registerProvider("calm-e2e", {
    baseUrl: "http://127.0.0.1/unused",
    apiKey: "test-only",
    api: "calm-e2e-api",
    models: [
      {
        id: "delayed",
        name: "Delayed Calm working-row fixture",
        reasoning: false,
        input: ["text"],
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        contextWindow: 4096,
        maxTokens: 128,
      },
      {
        id: "operational-error",
        name: "Calm gapless operational-row fixture",
        reasoning: false,
        input: ["text"],
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        contextWindow: 4096,
        maxTokens: 128,
      },
    ],
    streamSimple(model, _context, options) {
      const stream = createAssistantMessageEventStream();
      const output: AssistantMessage = {
        role: "assistant",
        content: [],
        api: model.api,
        provider: model.provider,
        model: model.id,
        usage: {
          input: 0,
          output: 0,
          cacheRead: 0,
          cacheWrite: 0,
          totalTokens: 0,
          cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
        },
        stopReason: "stop",
        timestamp: Date.now(),
      };
      void (async () => {
        if (model.id === "operational-error") {
          await new Promise((resolve) => setTimeout(resolve, 25));
          output.stopReason = "error";
          output.errorMessage = "CALM_OPERATIONAL_E2E_ERROR";
          stream.push({ type: "error", reason: "error", error: output });
          stream.end();
          return;
        }
        await new Promise((resolve) => setTimeout(resolve, 1500));
        if (options?.signal?.aborted) {
          output.stopReason = "aborted";
          stream.push({ type: "error", reason: "aborted", error: output });
          stream.end();
          return;
        }
        stream.push({ type: "start", partial: output });
        const block = { type: "text" as const, text: "" };
        output.content.push(block);
        stream.push({ type: "text_start", contentIndex: 0, partial: output });
        block.text = "CALM_WORKING_E2E_RESPONSE";
        stream.push({ type: "text_delta", contentIndex: 0, delta: block.text, partial: output });
        stream.push({ type: "text_end", contentIndex: 0, content: block.text, partial: output });
        stream.push({ type: "done", reason: "stop", message: output });
        stream.end();
      })();
      return stream;
    },
  });

  pi.registerCommand("calm-diagnostic-e2e", {
    description: "Add the Calm transient diagnostic fixture.",
    handler: async (_args, ctx) => {
      ctx.ui.notify("CALM_TRANSIENT_DIAGNOSTIC", "warning");
    },
  });
  pi.registerCommand("calm-inject-e2e", {
    description: "Inject one current Calm operational kind.",
    handler: async (args, ctx) => {
      const fixtures = new Map([
        ["watcher", "CURRENT_WATCHER_E2E /tmp/active-probe.status"],
        ["turn-end-guard", "CURRENT_TURN_END_E2E"],
        ["away-supervisor", "CURRENT_AWAY_E2E"],
        ["from-parent", "corr=0123456789abcdef CURRENT_FROM_MULTPLX_E2E"],
        ["launch-brief", "CURRENT_LAUNCH_BRIEF_E2E"],
      ] as const);
      const kind = args.trim() as Parameters<typeof encodeMultplxOperationalInput>[0];
      const body = fixtures.get(kind);
      if (!body) throw new Error(`unknown current operational kind: ${kind}`);
      const model = ctx.modelRegistry.find("calm-e2e", "operational-error");
      if (!model || !(await pi.setModel(model))) {
        throw new Error("could not select the deterministic Calm operational-error model");
      }
      await pi.sendUserMessage(encodeMultplxOperationalInput(kind, body), {
        deliverAs: "followUp",
      });
    },
  });
  pi.registerCommand("calm-working-e2e", {
    description: "Start the delayed native Working-row fixture.",
    handler: async (_args, ctx) => {
      const model = ctx.modelRegistry.find("calm-e2e", "delayed");
      if (!model || !(await pi.setModel(model))) {
        throw new Error("could not select the deterministic Calm E2E model");
      }
      await pi.sendUserMessage("CALM_WORKING_E2E_PROMPT");
    },
  });
}
TS
  printf '%s\n' '{"tui.input.submit":"alt+s"}' >"$config/keybindings.json"
  printf '%s\n' '{"hideThinkingBlock":true}' >"$config/settings.json"
  now=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
  cat >"$session_file" <<JSON
{"type":"session","version":3,"id":"11111111-1111-4111-8111-111111111111","timestamp":"$now","cwd":"$project"}
{"type":"message","id":"a0000001","parentId":null,"timestamp":"$now","message":{"role":"user","content":[{"type":"text","text":"Show a deterministic tool example."}],"timestamp":1}}
{"type":"message","id":"a0000002","parentId":"a0000001","timestamp":"$now","message":{"role":"assistant","content":[{"type":"thinking","thinking":"first internal reasoning block"},{"type":"text","text":"I will run one command."},{"type":"toolCall","id":"call_calm_e2e","name":"bash","arguments":{"command":"printf 'CALM_E2E_OUTPUT\\n'"}}],"api":"anthropic-messages","provider":"anthropic","model":"claude-sonnet-4-5","usage":{"input":1,"output":1,"cacheRead":0,"cacheWrite":0,"totalTokens":2,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"toolUse","timestamp":2}}
{"type":"message","id":"a0000003","parentId":"a0000002","timestamp":"$now","message":{"role":"toolResult","toolCallId":"call_calm_e2e","toolName":"bash","content":[{"type":"text","text":"CALM_E2E_OUTPUT"}],"details":{},"isError":false,"timestamp":3}}
{"type":"message","id":"a0000004","parentId":"a0000003","timestamp":"$now","message":{"role":"assistant","content":[{"type":"thinking","thinking":"second internal reasoning block"},{"type":"toolCall","id":"call_grep_e2e","name":"grep","arguments":{"pattern":"CALM_EXPORT_GREP","path":"."}},{"type":"toolCall","id":"call_find_e2e","name":"find","arguments":{"pattern":"CALM_EXPORT_FIND*","path":"."}}],"api":"anthropic-messages","provider":"anthropic","model":"claude-sonnet-4-5","usage":{"input":2,"output":1,"cacheRead":0,"cacheWrite":0,"totalTokens":3,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"toolUse","timestamp":4}}
{"type":"message","id":"a0000005","parentId":"a0000004","timestamp":"$now","message":{"role":"toolResult","toolCallId":"call_grep_e2e","toolName":"grep","content":[{"type":"text","text":"sample.txt:1:CALM_EXPORT_GREP"}],"details":{},"isError":false,"timestamp":5}}
{"type":"message","id":"a0000006","parentId":"a0000005","timestamp":"$now","message":{"role":"toolResult","toolCallId":"call_find_e2e","toolName":"find","content":[{"type":"text","text":"CALM_EXPORT_FIND.txt"}],"details":{},"isError":false,"timestamp":6}}
{"type":"message","id":"a0000007","parentId":"a0000006","timestamp":"$now","message":{"role":"assistant","content":[{"type":"thinking","thinking":"third internal reasoning block"},{"type":"toolCall","id":"call_watch_e2e","name":"mx_watch_arm_pi","arguments":{}}],"api":"anthropic-messages","provider":"anthropic","model":"claude-sonnet-4-5","usage":{"input":2,"output":1,"cacheRead":0,"cacheWrite":0,"totalTokens":3,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"toolUse","timestamp":7}}
{"type":"message","id":"a0000008","parentId":"a0000007","timestamp":"$now","message":{"role":"toolResult","toolCallId":"call_watch_e2e","toolName":"mx_watch_arm_pi","content":[{"type":"text","text":"watcher: started Pi extension arm child 1"}],"details":{"ok":true,"message":"watcher: started Pi extension arm child 1"},"isError":false,"timestamp":8}}
{"type":"custom","id":"a0000009","parentId":"a0000008","timestamp":"$now","customType":"broker-synthetic-input-presentation","data":{"content":"MULTPLX WATCHER WAKE: signal: /tmp/probe.status\\n\\nRun bin/mx-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.","kind":"watcher"}}
{"type":"custom_message","id":"a0000010","parentId":"a0000009","timestamp":"$now","customType":"broker-synthetic-input","content":"MULTPLX WATCHER WAKE: signal: /tmp/probe.status\\n\\nRun bin/mx-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.","display":false,"details":{"kind":"watcher"}}
{"type":"message","id":"a0000011","parentId":"a0000010","timestamp":"$now","message":{"role":"user","content":[{"type":"text","text":"MULTPLX WATCHER WAKE: can you explain this phrase?"}],"timestamp":11}}
{"type":"message","id":"a0000012","parentId":"a0000011","timestamp":"$now","message":{"role":"user","content":[{"type":"text","text":"Maintainer quote: \u2063MULTPLX_OP: v1 watcher: QUOTED_CURRENT_NEAR_MISS"}],"timestamp":12}}
{"type":"message","id":"a0000013","parentId":"a0000012","timestamp":"$now","message":{"role":"user","content":[{"type":"text","text":"MULTPLX_OP: v1 watcher: ASCII_ONLY_NEAR_MISS"}],"timestamp":13}}
{"type":"message","id":"a0000014","parentId":"a0000013","timestamp":"$now","message":{"role":"user","content":[{"type":"text","text":"Ordinary maintainer text before \u2063MULTPLX_OP: v1 watcher: EMBEDDED_CURRENT_NEAR_MISS"}],"timestamp":14}}
{"type":"message","id":"a0000015","parentId":"a0000014","timestamp":"$now","message":{"role":"user","content":[{"type":"text","text":"\u2063ordinary maintainer text after unrelated separator"}],"timestamp":15}}
{"type":"message","id":"a0000016","parentId":"a0000015","timestamp":"$now","message":{"role":"assistant","content":[{"type":"text","text":"The deterministic tool example is complete."}],"api":"anthropic-messages","provider":"anthropic","model":"claude-sonnet-4-5","usage":{"input":2,"output":1,"cacheRead":0,"cacheWrite":0,"totalTokens":3,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"stop","timestamp":16}}
JSON

  # Keep the complete fixture transcript in the viewport, including Pi 1.9's
  # fullscreen diagnostics after the synthetic operational turns.
  tmux -L "$TMUX_SOCKET" new-session -d -s "$TMUX_SESSION" -x 180 -y 160 \
    "cd '$project' && env MX_HOME='$home' PI_CODING_AGENT_DIR='$config' MX_OPERATIONAL_INPUT_SCRIPT='$OPERATIONAL_INPUT' PI_OFFLINE=1 pi --approve --no-skills --no-prompt-templates --no-context-files --session '$session_file'; rc=\$?; printf '\nPI_EXIT=%s\n' \"\$rc\"; sleep 30"
  wait_for_text "$default_snapshot" "The deterministic tool example is complete." \
    || fail "Pi calm E2E did not reach the restored session transcript"
  assert_contains "$(cat "$default_snapshot")" "CALM_E2E_OUTPUT" "calm mode was not off by default"
  assert_contains "$(cat "$default_snapshot")" "mx_watch_arm_pi" "Calm-off transcript did not show the Multplx watcher tool"
  assert_contains "$(cat "$default_snapshot")" "MULTPLX WATCHER WAKE: signal: /tmp/probe.status" "Calm-off transcript did not show the synthetic Multplx presentation row"
  assert_contains "$(cat "$default_snapshot")" "Thinking..." "reasoning fixture did not render Pi's collapsed thinking label"
  assert_contains "$(cat "$default_snapshot")" "mx-calm.ts" "project-local Pi calm extension did not auto-load"
  # shellcheck disable=SC2016 # Backticks are literal prompt markup.
  assert_not_contains "$(cat "$default_snapshot")" 'Run `bin/mx-session-start.sh` now' \
    "native session-start context unexpectedly rendered while Calm was off"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" C-o
  wait_for_text "$expanded_snapshot" "$expansion_hint" "sample.txt:1:CALM_EXPORT_GREP" "CALM_E2E_OUTPUT" || {
    cat "$expanded_snapshot" >&2
    fail "Ctrl+O did not show the startup hint, expanded grep result, and existing Bash output in the same frame"
  }

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/calm"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  # During a shrinking redraw tmux can show the new reply above the old
  # watcher result, synthetic wake and a second copy of the same reply.
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 120 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$hidden_snapshot"
    if [ "$(cat "$home/config/calm" 2>/dev/null)" = on ] &&
      ! grep -Eq 'CALM_E2E_OUTPUT|Thinking\.\.\.|mx_watch_arm_pi|/calm' "$hidden_snapshot" &&
      ! grep -Fq -e "watcher: started Pi extension arm child" -e "MULTPLX WATCHER WAKE: signal: /tmp/probe.status" "$hidden_snapshot" &&
      grep -Fq "Show a deterministic tool example." "$hidden_snapshot" &&
      [ "$(grep -Fc "The deterministic tool example is complete." "$hidden_snapshot")" -eq 1 ]; then
      break
    fi
    sleep 0.05
    active_screen_wait=$((active_screen_wait + 1))
  done
  assert_not_contains "$(cat "$hidden_snapshot")" "CALM_E2E_OUTPUT" "/calm left tool result output in the transcript"
  assert_not_contains "$(cat "$hidden_snapshot")" "calm transcript" "/calm added a persistent Calm status row"
  [ "$(cat "$home/config/calm")" = on ] || fail "/calm did not persist its active choice"
  assert_not_contains "$(cat "$hidden_snapshot")" "CALM_EXPORT_GREP" "/calm left the grep row in the transcript"
  assert_not_contains "$(cat "$hidden_snapshot")" "CALM_EXPORT_FIND" "/calm left the find row in the transcript"
  assert_not_contains "$(cat "$hidden_snapshot")" "\$ printf" "/calm left the tool-call row in the transcript"
  assert_not_contains "$(cat "$hidden_snapshot")" "Thinking..." "/calm left collapsed thinking labels in the transcript"
  assert_not_contains "$(cat "$hidden_snapshot")" "mx_watch_arm_pi" "/calm left the Multplx watcher tool call shell in the transcript"
  assert_not_contains "$(cat "$hidden_snapshot")" "watcher: started Pi extension arm child" "/calm left the Multplx watcher tool result in the transcript"
  assert_not_contains "$(cat "$hidden_snapshot")" "MULTPLX WATCHER WAKE: signal: /tmp/probe.status" "/calm left a synthetic Multplx user-role presentation in the transcript"
  assert_not_contains "$(cat "$hidden_snapshot")" "Tool activity is hidden where supported" "/calm appended its own command-status row"
  assert_contains "$(cat "$hidden_snapshot")" "Show a deterministic tool example." "/calm removed a genuine user prompt"
  assert_contains "$(cat "$hidden_snapshot")" "MULTPLX WATCHER WAKE: can you explain this phrase?" "/calm hid a genuine near-miss user prompt"
  for near_miss in \
    QUOTED_CURRENT_NEAR_MISS \
    ASCII_ONLY_NEAR_MISS \
    EMBEDDED_CURRENT_NEAR_MISS \
    "ordinary maintainer text after unrelated separator"
  do
    assert_contains "$(cat "$hidden_snapshot")" "$near_miss" "/calm hid the genuine operational near miss $near_miss"
  done
  assert_contains "$(cat "$hidden_snapshot")" "I will run one command." "/calm removed assistant conversation before a tool"
  assert_contains "$(cat "$hidden_snapshot")" "The deterministic tool example is complete." "/calm removed assistant conversation after a tool"
  [ "$active_screen_wait" -lt 120 ] || fail "/calm did not finish redrawing a single copy of the transcript"

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/calm-diagnostic-e2e"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 120 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$active_before_snapshot"
    if grep -Fq "Warning: CALM_TRANSIENT_DIAGNOSTIC" "$active_before_snapshot" &&
      ! grep -Fq "/calm-diagnostic-e2e" "$active_before_snapshot"; then
      break
    fi
    sleep 0.05
    active_screen_wait=$((active_screen_wait + 1))
  done
  assert_contains "$(cat "$active_before_snapshot")" "Warning: CALM_TRANSIENT_DIAGNOSTIC" "transient diagnostic fixture was not shown"
  assert_not_contains "$(cat "$active_before_snapshot")" "/calm-diagnostic-e2e" "transient diagnostic command did not leave the editor"

  for fixture in \
    "watcher|CURRENT_WATCHER_E2E" \
    "turn-end-guard|CURRENT_TURN_END_E2E" \
    "away-supervisor|CURRENT_AWAY_E2E" \
    "from-parent|CURRENT_FROM_MULTPLX_E2E" \
    "launch-brief|CURRENT_LAUNCH_BRIEF_E2E"
  do
    kind=${fixture%%|*}
    needle=${fixture#*|}
    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/calm-inject-e2e $kind"
    tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
    active_wait=0
    while ! grep -F '"role":"user"' "$session_file" 2>/dev/null |
      grep -Fq "$needle" && [ "$active_wait" -lt 120 ]; do
      sleep 0.05
      active_wait=$((active_wait + 1))
    done
    grep -F '"role":"user"' "$session_file" |
      grep -Fq "$needle" \
      || fail "current operational kind $kind did not retain user-role delivery while Calm was active"
    sleep 0.1
  done
  node - "$session_file" <<'JS' || fail "native Pi did not preserve every exact current operational kind"
const fs = require("node:fs");
const entries = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").map(JSON.parse);
const nativeSessionStart = entries.find((entry) =>
  entry.type === "custom_message" &&
  entry.customType === "multplx-sessionstart-nudge"
);
if (
  !nativeSessionStart ||
  nativeSessionStart.display !== false ||
  nativeSessionStart.details?.kind !== "session-start" ||
  !nativeSessionStart.content?.startsWith("\u2063MULTPLX_OP: v1 session-start: ")
) {
  throw new Error(`native session-start provenance was not retained: ${JSON.stringify(nativeSessionStart)}`);
}
const expected = new Map([
  ["CURRENT_WATCHER_E2E", "watcher"],
  ["CURRENT_TURN_END_E2E", "turn-end-guard"],
  ["CURRENT_AWAY_E2E", "away-supervisor"],
  ["CURRENT_FROM_MULTPLX_E2E", "from-parent"],
  ["CURRENT_LAUNCH_BRIEF_E2E", "launch-brief"],
]);
const current = entries.filter((entry) =>
  entry.type === "message" &&
  entry.message?.role === "user" &&
  [...expected.keys()].some((needle) => JSON.stringify(entry.message.content).includes(needle))
);
if (current.length !== expected.size) {
  throw new Error(`expected ${expected.size} user-role current entries, found ${current.length}: ${JSON.stringify(current)}`);
}
for (const [needle, kind] of expected) {
  const entry = current.find((candidate) => JSON.stringify(candidate.message.content).includes(needle));
  const text = entry?.message.content?.find((item) => item.type === "text")?.text;
  const exactEnvelope = kind === "from-parent"
    ? text?.startsWith("[mx-from-parent]\u2063corr=0123456789abcdef ")
    : text?.startsWith(`\u2063MULTPLX_OP: v1 ${kind}: `);
  if (!entry || !exactEnvelope) {
    throw new Error(`expected exact user-role ${needle} as ${kind}, found ${JSON.stringify(entry)}`);
  }
}
JS
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 120 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$active_hidden_snapshot"
    if grep -Fq " Error:" "$active_hidden_snapshot" &&
      ! grep -Fq "/calm-inject-e2e" "$active_hidden_snapshot"; then
      break
    fi
    sleep 0.05
    active_screen_wait=$((active_screen_wait + 1))
  done
  assert_not_contains "$(cat "$active_hidden_snapshot")" "/calm-inject-e2e" "synthetic lifecycle command did not leave the editor"
  # shellcheck disable=SC2016 # Backticks are literal prompt markup.
  assert_not_contains "$(cat "$active_hidden_snapshot")" 'Run `bin/mx-session-start.sh` now' \
    "Calm showed the native session-start operational input"
  for hidden in \
    CURRENT_WATCHER_E2E \
    CURRENT_TURN_END_E2E \
    CURRENT_AWAY_E2E \
    CURRENT_FROM_MULTPLX_E2E \
    CURRENT_LAUNCH_BRIEF_E2E
  do
    assert_not_contains "$(cat "$active_hidden_snapshot")" "$hidden" "Calm rendered operational input $hidden"
  done
  assert_contains "$(cat "$active_hidden_snapshot")" "Warning: CALM_TRANSIENT_DIAGNOSTIC" "operational arrival lost its preceding transient diagnostic"
  assert_contains "$(cat "$active_hidden_snapshot")" " Error:" "operational delivery did not produce a transient provider diagnostic"
  hash_before=$(shasum -a 256 "$session_file" | awk '{print $1}')

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/export $export_file"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  active_wait=0
  while [ ! -s "$export_file" ] && [ "$active_wait" -lt 120 ]; do
    sleep 0.05
    active_wait=$((active_wait + 1))
  done
  [ -s "$export_file" ] || fail "/export did not complete while calm mode was on"
  node - "$export_file" <<'JS' || fail "calm-mode HTML export lost tool data or persisted synthetic provenance"
const html = require("node:fs").readFileSync(process.argv[2], "utf8");
const match = html.match(/<script id="session-data" type="application\/json">([^<]+)<\/script>/);
if (!match) process.exit(1);
const session = JSON.parse(Buffer.from(match[1], "base64").toString("utf8"));
for (const id of ["call_grep_e2e", "call_find_e2e", "call_watch_e2e"]) {
  const rendered = session.renderedTools?.[id];
  if (!rendered?.callHtml || !rendered?.resultHtmlExpanded) process.exit(1);
}
const entries = session.session?.entries ?? session.entries ?? [];
const serialized = JSON.stringify(entries);
if (!serialized.includes("broker-synthetic-input") || !serialized.includes("/tmp/probe.status")) process.exit(1);
const synthetic = entries.find((entry) => entry.type === "custom_message" && entry.customType === "broker-synthetic-input");
if (!synthetic || synthetic.display) process.exit(1);
JS
  chrome=$(find_chrome) || fail "Chrome or Chromium is required for rendered export DOM assertions"
  # A throwaway Chrome profile alone still permits macOS Keychain requests.
  local chrome_flags=(--headless=new)
  if [ "$(uname -s)" = Darwin ]; then
    chrome_flags+=(--use-mock-keychain --password-store=basic)
  fi
  "$chrome" "${chrome_flags[@]}" \
    --disable-gpu \
    --no-sandbox \
    --user-data-dir="$TMP_ROOT/chrome-profile" \
    --virtual-time-budget=2000 \
    --dump-dom \
    "file://$export_file" >"$export_dom" 2>/dev/null &
  chrome_pid=$!
  chrome_wait=0
  while kill -0 "$chrome_pid" 2>/dev/null && [ "$chrome_wait" -lt 100 ]; do
    grep -Fq '</html>' "$export_dom" 2>/dev/null && break
    sleep 0.1
    chrome_wait=$((chrome_wait + 1))
  done
  kill "$chrome_pid" 2>/dev/null || true
  chrome_wait=0
  while kill -0 "$chrome_pid" 2>/dev/null && [ "$chrome_wait" -lt 10 ]; do
    sleep 0.1
    chrome_wait=$((chrome_wait + 1))
  done
  kill -KILL "$chrome_pid" 2>/dev/null || true
  wait "$chrome_pid" 2>/dev/null || true
  grep -Fq '</html>' "$export_dom" 2>/dev/null \
    || fail "could not render calm-mode HTML export DOM"
  node - "$export_dom" "$version" <<'JS' || fail "rendered export DOM violated the Calm conversation boundary"
const dom = require("node:fs").readFileSync(process.argv[2], "utf8");
const version = process.argv[3];
const messages = dom.match(/<div id="messages">([\s\S]*?)<\/main>/)?.[1];
const tree = dom.match(/<div[^>]*id="tree-container"[^>]*>([\s\S]*?)<div[^>]*id="tree-status"/)?.[1];
if (!messages || !tree) throw new Error("rendered messages or session tree is missing");
if (!/<div class="user-message"[^>]*>[\s\S]*Show a deterministic tool example\./.test(messages)) throw new Error("genuine user prompt missing");
if (!/<div class="assistant-message"[^>]*>[\s\S]*The deterministic tool example is complete\./.test(messages)) throw new Error("genuine assistant response missing");
if (messages.includes('<div class="hook-message"')) throw new Error("legacy hook message showed in chat");
if (version === "1.9.0") {
  // Pi 1.9 keeps display:false entries in the stock export with an opt-in toggle.
  const hiddenEntry = /<div class="hook-message hook-message-hidden"[^>]*>[\s\S]*?<div class="hook-type">\[broker-synthetic-input\] · Hidden in terminal<\/div>/;
  const hiddenByDefault = /body:not\(\.show-hidden-messages\) \.hook-message-hidden\s*\{\s*display:\s*none/;
  if (!hiddenEntry.test(messages) || !hiddenByDefault.test(dom) || /<body[^>]*class="[^\"]*show-hidden-messages/.test(dom)) {
    throw new Error("legacy synthetic input is not hidden by default");
  }
} else if (messages.includes("[broker-synthetic-input]")) {
  throw new Error("legacy synthetic input showed in chat");
}
for (const current of ["CURRENT_WATCHER_E2E", "CURRENT_TURN_END_E2E", "CURRENT_AWAY_E2E", "CURRENT_FROM_MULTPLX_E2E", "CURRENT_LAUNCH_BRIEF_E2E"]) {
  if (!messages.includes(current)) throw new Error(`stock export omitted ${current}`);
}
if (!tree.includes("broker-synthetic-input") || !tree.includes("/tmp/probe.status")) throw new Error("session tree omitted legacy diagnostic input");
JS

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/calm"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  # Pi can publish earlier rows while the rest of the transcript is still being redrawn.
  wait_for_text "$restored_snapshot" \
    "CALM_E2E_OUTPUT" "mx_watch_arm_pi" "MULTPLX WATCHER WAKE: signal: /tmp/probe.status" \
    "CURRENT_WATCHER_E2E /tmp/active-probe.status" "CURRENT_TURN_END_E2E" \
    "CURRENT_AWAY_E2E" "CURRENT_FROM_MULTPLX_E2E" "CURRENT_LAUNCH_BRIEF_E2E" \
    "Warning: CALM_TRANSIENT_DIAGNOSTIC" " Error:" "Thinking..." "sample.txt:1:CALM_EXPORT_GREP" || {
    cat "$restored_snapshot" >&2
    fail "second /calm did not restore tools, diagnostics, and every operational row in the same frame"
  }
  assert_not_contains "$(cat "$restored_snapshot")" "Navigated to selected point" "second /calm added a navigation status row"

  hash_after=$(shasum -a 256 "$session_file" | awk '{print $1}')
  [ "$hash_before" = "$hash_after" ] || fail "/calm changed the persisted session or context data"

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/calm"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 120 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$working_snapshot"
    if ! grep -Fq "CALM_E2E_OUTPUT" "$working_snapshot" &&
      ! grep -Fq "/calm" "$working_snapshot"; then
      break
    fi
    sleep 0.05
    active_screen_wait=$((active_screen_wait + 1))
  done
  [ "$(cat "$home/config/calm")" = on ] || fail "third /calm did not persist the active choice"

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/calm-working-e2e"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  active_screen_wait=0
  while [ "$active_screen_wait" -lt 120 ]; do
    tmux -L "$TMUX_SOCKET" capture-pane -p -t "$TMUX_SESSION" >"$working_snapshot"
    if grep -Fq "$working_hint" "$working_snapshot" &&
      grep -Fq "CALM_WORKING_E2E_PROMPT" "$working_snapshot" &&
      ! grep -Fq "CALM_WORKING_E2E_RESPONSE" "$working_snapshot"; then
      break
    fi
    sleep 0.025
    active_screen_wait=$((active_screen_wait + 1))
  done
  assert_contains "$(cat "$working_snapshot")" "$working_hint" "Calm hid Pi's built-in Working row during a real provider wait"
  assert_contains "$(cat "$working_snapshot")" "CALM_WORKING_E2E_PROMPT" "Working was sampled before the real provider began"
  assert_not_contains "$(cat "$working_snapshot")" "CALM_WORKING_E2E_RESPONSE" "Working was sampled after the provider settled"
  assert_not_contains "$(cat "$working_snapshot")" "calm transcript" "the real provider wait showed a persistent Calm status row"
  assert_not_contains "$(cat "$working_snapshot")" "MULTPLX WATCHER WAKE: signal: /tmp/probe.status" "the real provider wait restored a hidden operational row"
  wait_for_text "$working_response_snapshot" "CALM_WORKING_E2E_RESPONSE" \
    || fail "the deterministic provider did not settle after proving Pi's Working row"

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/quit"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  wait_for_text "$working_response_snapshot" "PI_EXIT=0" \
    || fail "Pi did not exit cleanly before the Calm persistence restart"
  tmux -L "$TMUX_SOCKET" kill-session -t "$TMUX_SESSION" 2>/dev/null || true

  tmux -L "$TMUX_SOCKET" new-session -d -s "$TMUX_SESSION" -x 180 -y 160 \
    "cd '$project' && env MX_HOME='$home' PI_CODING_AGENT_DIR='$config' MX_OPERATIONAL_INPUT_SCRIPT='$OPERATIONAL_INPUT' PI_OFFLINE=1 pi --approve --no-skills --no-prompt-templates --no-context-files --session '$session_file'; rc=\$?; printf '\nPI_EXIT=%s\n' \"\$rc\"; sleep 30"
  wait_for_text "$restarted_snapshot" "CALM_WORKING_E2E_RESPONSE" \
    || fail "Pi did not restore the persisted session after restart"
  assert_not_contains "$(cat "$restarted_snapshot")" "CALM_E2E_OUTPUT" "restart/resume reset Calm and restored a tool row"
  assert_not_contains "$(cat "$restarted_snapshot")" "mx_watch_arm_pi" "restart/resume reset Calm and restored the Multplx watcher tool"
  assert_not_contains "$(cat "$restarted_snapshot")" "MULTPLX WATCHER WAKE: signal: /tmp/probe.status" "restart/resume reset Calm and restored a legacy presentation row"
  for hidden in \
    CURRENT_WATCHER_E2E \
    CURRENT_TURN_END_E2E \
    CURRENT_AWAY_E2E \
    CURRENT_FROM_MULTPLX_E2E \
    CURRENT_LAUNCH_BRIEF_E2E
  do
    assert_not_contains "$(cat "$restarted_snapshot")" "$hidden" "restart/resume rendered operational input $hidden"
  done
  assert_not_contains "$(cat "$restarted_snapshot")" "calm transcript" "restart/resume added a persistent Calm status row"
  assert_contains "$(cat "$restarted_snapshot")" "CALM_WORKING_E2E_PROMPT" "restart/resume removed a genuine user prompt"
  assert_contains "$(cat "$restarted_snapshot")" "CALM_WORKING_E2E_RESPONSE" "restart/resume removed a genuine assistant response"
  [ "$(cat "$home/config/calm")" = on ] || fail "restart/resume changed the persisted active choice"

  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/calm"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  wait_for_text "$resumed_restored_snapshot" "CALM_E2E_OUTPUT" \
    || fail "/calm after restart did not restore ordinary transcript rows"
  [ "$(cat "$home/config/calm")" = off ] || fail "/calm after restart did not persist the inactive choice"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" -l "/quit"
  tmux -L "$TMUX_SOCKET" send-keys -t "$TMUX_SESSION" M-s
  pass "Pi calm native E2E keeps Working and maintainer turns visible, hides exact operational user rows without changing persistence, restores them Calm-off, survives restart, and preserves export plus Ctrl+O behavior"
}

test_static_contract
test_home_resolution
test_rendering_and_session_lifecycle
test_operational_followup_turn_e2e
test_hidden_block_geometry_e2e
test_interactive_terminal_e2e
