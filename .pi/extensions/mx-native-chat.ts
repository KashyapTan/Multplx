// Keep native Mac controls on the Pi process that already owns the conversation.
import { createHash, randomUUID } from "node:crypto";
import { closeSync, constants, fstatSync, openSync, lstatSync, mkdtempSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type Server } from "node:net";
import { join } from "node:path";
import { getSupportedThinkingLevels } from "@earendil-works/pi-ai";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

type Request = {
  token: string;
  sessionID: string;
  method: string;
  id?: string;
  add?: { name: string; revision: string };
  remove?: { name: string; revision: string };
  expectedModel?: string;
  expectedEffort?: string;
  requestID?: string;
  text?: string;
  leafID?: string;
};

const limit = 512 * 1024;

function ownedJson(path: string) {
  if (!path.startsWith("/")) throw new Error("Missing absolute configuration path.");
  const file = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const stat = fstatSync(file);
    if (!stat.isFile() || stat.nlink !== 1 || stat.uid !== process.getuid?.() || stat.size > 8 * 1024 * 1024
      || (stat.mode & 0o022) !== 0) throw new Error("Unsafe configuration.");
    return JSON.parse(readFileSync(file, "utf8"));
  } finally {
    closeSync(file);
  }
}

const digest = (text: string) => createHash("sha256").update(text).digest("hex");

export default function (pi: ExtensionAPI) {
  const home = process.env.MX_HOME ?? "";
  if (process.platform !== "darwin" || !home.startsWith("/") || process.env.MX_TASK_ID) return;
  const state = join(home, "state");
  const receipt = join(state, `.pi-native-control.${process.pid}.json`);
  let active: { server: Server; directory: string; token: string } | undefined;
  let applying = false;
  let pending: { text: string; confirm: () => void } | undefined;
  const submissions = new Set<string>();

  // sendUserMessage returns void. Only an exact user event acknowledges input.
  pi.on("message_start", (event) => {
    if (!pending || event.message.role !== "user") return;
    const content = event.message.content;
    const text = typeof content === "string" ? content
      : content.length === 1 && content[0]?.type === "text" ? content[0].text : undefined;
    if (text === pending.text) pending.confirm();
  });

  function ownsSession(): boolean {
    try {
      const lock = join(state, ".lock");
      const stat = lstatSync(lock);
      return stat.isFile() && stat.uid === process.getuid?.() && stat.size <= 32
        && readFileSync(lock, "utf8").trim() === String(process.pid);
    } catch { return false; }
  }

  const registered = new Map<string, string>();
  const profile = join(process.env.PI_CODING_AGENT_DIR ?? join(process.env.HOME ?? "", ".pi/agent"), "mcp.json");

  // The socket accepts a name and revision, never a command. Only use the
  // literal entry just written by mx mcp add to this exact Pi profile.
  function updateMcp({ add, remove }: Request, ctx: ExtensionContext) {
    const edit = add ?? remove;
    if (!edit || applying || !process.env.HOME || (add && remove) || !ctx.isIdle() || ctx.hasPendingMessages()
      || !/^[A-Za-z0-9_-]{1,64}$/.test(edit.name) || !/^[a-f0-9]{32}$/.test(edit.revision)) return false;
    const { name, revision } = edit;
    const config = process.env.XDG_CONFIG_HOME ?? join(process.env.HOME, ".config");
    const receipt = ownedJson(join(config, "multplx/mcp.json"))[name];
    if (remove) {
      if (receipt || registered.get(name) !== revision) return false;
      pi.unregisterMcpServer(name);
      registered.delete(name);
      return true;
    }
    if (receipt?.revision !== revision || receipt.targets?.pi?.profile !== digest(profile)) return false;
    const raw = ownedJson(profile).mcpServers?.[name];
    if (!raw || Object.keys(raw).some(key => !["command", "args", "url"].includes(key))) return false;
    // mx hashes sorted JSON keys for both supported entry shapes.
    const entry = receipt.transport === "stdio" ? { args: raw.args, command: raw.command } : { url: raw.url };
    if (digest(JSON.stringify(entry)) !== receipt.targets.pi.digest
      || Object.keys(raw).length !== Object.keys(entry).length) return false;
    pi.registerMcpServer(name, entry);
    registered.set(name, revision);
    return true;
  }

  function selectedModel(ctx: ExtensionContext) {
    return ctx.model && `${ctx.model.provider}/${ctx.model.id}`;
  }

  function options(ctx: ExtensionContext) {
    const model = selectedModel(ctx);
    const effort = pi.getThinkingLevel();
    const models = ctx.scopedModels.length ? ctx.scopedModels.map(({ model }) => model) : ctx.modelRegistry.getAvailable();
    const efforts = ctx.model ? getSupportedThinkingLevels(ctx.model) : [];
    return { model, effort, models, efforts };
  }

  async function dispatch(request: Request, ctx: ExtensionContext, token: string, sessionID: string) {
    if (!ctx.isProjectTrusted() || !ownsSession() || active?.token !== token || request.token !== token || request.sessionID !== sessionID
      || ctx.sessionManager.getSessionId() !== sessionID) throw new Error("The Pi session changed. Reopen its controls.");

    if (request.method === "activity") {
      return {
        sessionID, transcriptPath: ctx.sessionManager.getSessionFile(), leafID: ctx.sessionManager.getLeafId(),
        model: selectedModel(ctx), effort: pi.getThinkingLevel(), contextWindow: ctx.model?.contextWindow,
      };
    }
    if (request.method === "send") {
      const { requestID, text } = request;
      if (typeof text !== "string" || !text.trim() || text.trimStart().startsWith("/")
        || /[\x00-\x08\x0b-\x1f\x7f-\x9f]/u.test(text) || Buffer.byteLength(text) > 256_000
        || typeof requestID !== "string" || !/^[a-f0-9-]{36}$/.test(requestID) || submissions.has(requestID)) {
        throw new Error("Pi rejected the message or duplicate request.");
      }
      if (applying || !ctx.isIdle() || ctx.hasPendingMessages() || ctx.ui.getEditorText() !== "") {
        throw new Error("Finish the current Pi turn or draft before sending.");
      }
      if ((request.leafID ?? null) !== ctx.sessionManager.getLeafId()) {
        throw new Error("The Pi conversation changed. Review it before sending.");
      }
      submissions.add(requestID);
      applying = true;
      try {
        const confirmed = await new Promise<boolean>((resolve) => {
          const timeout = setTimeout(() => resolve(false), 4_000);
          pending = { text, confirm: () => { clearTimeout(timeout); resolve(true); } };
          try { pi.sendUserMessage(text); }
          catch { clearTimeout(timeout); resolve(false); }
        });
        const same = active?.token === token && ownsSession() && ctx.isProjectTrusted()
          && ctx.sessionManager.getSessionId() === sessionID;
        return { sessionID, submitted: confirmed && same ? requestID : null };
      } finally {
        pending = undefined;
        applying = false;
      }
    }
    if (request.method === "mcp") {
      // Only return names from the current session's registered MCP namespaces.
      // Registration can outlive a connection and is not a health check.
      const canRegister = typeof pi.registerMcpServer === "function" && typeof pi.unregisterMcpServer === "function";
      let accepted = false;
      if (canRegister && (request.add || request.remove)) {
        try { accepted = updateMcp(request, ctx); } catch { /* Pending the next Pi reload. */ }
      }
      const mcpTools: Record<string, string[]> = Object.create(null);
      for (const { name, namespace, exposure } of pi.getAllTools()) {
        if (exposure === "hidden") continue;
        if (!namespace?.name.startsWith("mcp__") || !name.startsWith(namespace.name + "__")) continue;
        const server = namespace.aliases?.find(alias => alias.replaceAll("-", "_") === namespace.name.slice(5))
          ?? namespace.name.slice(5);
        (mcpTools[server] ??= []).push(name.slice(namespace.name.length + 2));
      }
      return { sessionID, mcpTools, canRegister, accepted, profileDigest: digest(profile) };
    }
    const { model, effort, models, efforts } = options(ctx);
    if (request.method === "capabilities") {
      const commands = pi.getCommands().map(({ name, description }) => ({ name, detail: description }));
      return {
        sessionID, commands,
        models: models.map(({ id, name, provider }) => ({ id: `${provider}/${id}`, title: name, detail: provider })),
        efforts, model, effort,
      };
    }
    if (applying || !ctx.isIdle() || ctx.hasPendingMessages()) throw new Error("Wait for the current Pi turn to finish.");
    if (request.expectedModel !== model || request.expectedEffort !== effort) {
      throw new Error("The Pi settings changed. Reopen the picker.");
    }

    applying = true;
    try {
      if (request.method === "model") {
        const next = models.find(({ provider, id }) => `${provider}/${id}` === request.id);
        if (!next || !await pi.setModel(next) || selectedModel(ctx) !== request.id) throw new Error("Pi did not confirm that model.");
      } else if (request.method === "effort") {
        const next = efforts.find(level => level === request.id);
        if (!next) throw new Error("This Pi model does not offer that reasoning level.");
        pi.setThinkingLevel(next);
        if (pi.getThinkingLevel() !== next) throw new Error("Pi did not confirm that reasoning level.");
      } else {
        throw new Error("Pi does not provide that native control.");
      }
      if (!ctx.isProjectTrusted() || !ownsSession() || active?.token !== token || ctx.sessionManager.getSessionId() !== sessionID) {
        throw new Error("The Pi session changed before the setting could be confirmed.");
      }
      return { sessionID, model: selectedModel(ctx), effort: pi.getThinkingLevel() };
    } finally {
      applying = false;
    }
  }

  function stop() {
    if (!active) return;
    const { token, directory, server } = active;
    active = undefined;
    server.close();
    try {
      if (JSON.parse(readFileSync(receipt, "utf8")).token === token) rmSync(receipt, { force: true });
    } catch { /* A reader may have observed the session exit first. */ }
    try { rmSync(directory, { recursive: true, force: true }); } catch { /* Shutdown is best effort. */ }
  }

  function publish(ctx: ExtensionContext) {
    if (active || ctx.mode !== "tui" || !ctx.isProjectTrusted() || !ownsSession() || !Array.isArray(ctx.scopedModels)) return;
    const sessionID = ctx.sessionManager.getSessionId();
    const token = randomUUID();
    const directory = mkdtempSync("/tmp/mxpi-");
    const socketPath = join(directory, "s");
    const server = createServer(connection => {
      let line = "";
      let ready = true;
      connection.setEncoding("utf8");
      connection.setTimeout(6_000, () => connection.destroy());
      connection.on("error", () => connection.destroy());
      connection.on("data", (part: string) => {
        if (!ready) return;
        line += part;
        if (Buffer.byteLength(line) > limit) return connection.destroy();
        if (!line.includes("\n")) return;
        ready = false;
        void Promise.resolve().then(() => dispatch(JSON.parse(line), ctx, token, sessionID)).then(
          result => connection.end(JSON.stringify({ result }) + "\n"),
          error => connection.end(JSON.stringify({ error: String(error?.message || "Pi rejected the request.") }) + "\n"),
        );
      });
    });
    active = { server, directory, token };
    server.on("error", () => { if (active?.token === token) stop(); });
    server.listen(socketPath, () => {
      if (active?.token !== token) return;
      if (!ownsSession()) return stop();
      const temporary = `${receipt}.${token}.tmp`;
      try {
        const record = { schema: "mx-pi-native-control.v1", supportsSend: true, pid: process.pid, home: realpathSync(home), sessionID, token, socketPath };
        writeFileSync(temporary, JSON.stringify(record), { flag: "wx", mode: 0o600 });
        renameSync(temporary, receipt);
      } catch {
        rmSync(temporary, { force: true });
        stop();
      }
    });
    server.unref();
  }

  function publishSafely(ctx: ExtensionContext) {
    try { publish(ctx); } catch { stop(); }
  }

  pi.on("session_start", (_event, ctx) => publishSafely(ctx));
  pi.on("agent_settled", (_event, ctx) => publishSafely(ctx));
  pi.on("session_shutdown", stop);
}
