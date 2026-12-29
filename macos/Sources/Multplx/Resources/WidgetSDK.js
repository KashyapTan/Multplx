// Runs before authored markup, in an opaque frame. All privileged checks also run outside it.
(() => {
    "use strict";
    const channel = new MessageChannel();
    const port = channel.port1;
    const script = document.currentScript;
    const challenge = script.dataset.challenge;
    script.removeAttribute("data-challenge");
    const send = port.postMessage.bind(port);
    const listeners = new Map();
    const storageListeners = new Set();
    const conflicts = new WeakSet();
    const pending = new Map();
    const feeds = new Map();
    const sources = new Set(["nba.liveScores", "jira.assigned", "git.changes", "workspace.summary"]);
    let context, initialize, loaded = false, started = false, suspended = false, destroyed = false;
    let sequence = 0, paint, deadline, ready = false;

    function on(event, fn) {
        if (destroyed || typeof fn !== "function") throw new Error("Invalid widget listener");
        if (!listeners.has(event)) listeners.set(event, new Set());
        const group = listeners.get(event);
        group.add(fn);
        return () => group.delete(fn);
    }

    function emit(name) {
        for (const fn of Array.from(listeners.get(name) ?? [])) fn(context);
    }

    function onChange(fn) {
        if (destroyed || typeof fn !== "function") throw new Error("Invalid widget listener");
        if (storageListeners.size >= 32) throw new Error("Too many subscriptions");
        storageListeners.add(fn);
        return () => storageListeners.delete(fn);
    }

    function stop() {
        for (const task of pending.values()) {
            clearTimeout(task.timer);
            task.reject(new Error("Widget is inactive"));
        }
        pending.clear();
        for (const feed of feeds.values()) {
            clearTimeout(feed.timer);
            feed.running = false;
            feed.epoch++;
            rejectReaders(feed, new Error("Widget is inactive"));
            release(feed);
        }
    }

    function destroy() {
        if (destroyed) return;
        destroyed = true;
        clearTimeout(deadline);
        cancelAnimationFrame(paint);
        stop();
        feeds.clear();
        storageListeners.clear();
        port.close();
        window.removeEventListener("load", load);
        window.removeEventListener("error", fail);
        window.removeEventListener("unhandledrejection", unhandled);
        window.removeEventListener("pagehide", destroy);
        try { emit("destroy"); } finally { listeners.clear(); }
    }

    function unhandled(event) {
        // Legacy handlers may omit catch. Keep their work visible alongside
        // the native reload action only for a confirmed stale document.
        // Multiple promise branches can reject with the same object.
        if (!conflicts.has(event?.reason)) fail();
    }

    function fail() {
        if (!destroyed) {
            send("error");
            destroy();
        }
    }

    async function request(method, args = {}) {
        if (!started || destroyed || suspended) throw new Error("Widget is inactive");
        if (context.preview && method !== "storage.read") throw new Error("Preview is read-only");
        if (!ready && method !== "storage.read") throw new Error("Call this method from multplx.on('ready', ...) after initialization");
        if (pending.size >= 8) throw new Error("Too many widget requests");
        const id = ++sequence;
        const raw = JSON.stringify({id, method, args});
        if (new TextEncoder().encode(raw).length > 128 * 1024)
            throw new Error("Widget request exceeds 128 KiB");
        // Swift allows up to 20 seconds for a background data response. Each
        // request returns a snapshot or a delay while the broker works.
        const timeout = method === "data.read" ? 25000 : method.startsWith("storage.") ? 10000 : 60000;
        return new Promise((resolve, reject) => {
            const timer = setTimeout(() => {
                pending.delete(id);
                reject(new Error("Host request timed out"));
            }, timeout);
            pending.set(id, {method, resolve, reject, timer});
            send(raw);
        });
    }

    // One scheduler per named projection. Only the broker chooses when data can be refreshed.
    function isPublic(name) {
        return typeof name === "string" && /^public\.[a-z][a-z0-9-]{0,31}$/.test(name);
    }

    function source(name) {
        if (!sources.has(name) && !isPublic(name)) throw new Error("Unknown data source");
        if (!started || suspended || destroyed) throw new Error("Widget is inactive");
        if (context.preview) throw new Error("Data unavailable in preview");
        if (!feeds.has(name) && feeds.size >= 7) throw new Error("Too many data sources");
        if (!feeds.has(name)) feeds.set(name, {
            name, watchers: new Set(), readers: new Set(), epoch: 0, running: false
        });
        return feeds.get(name);
    }

    function rejectReaders(feed, error) {
        for (const task of feed.readers) {
            clearTimeout(task.timer);
            task.reject(error);
        }
        feed.readers.clear();
    }

    function release(feed) {
        if (feed.readers.size || feed.watchers.size) return;
        clearTimeout(feed.timer);
        feed.epoch++;
        if (feeds.get(feed.name) === feed) feeds.delete(feed.name);
    }

    // A new caller may arrive during a long refresh delay. Recheck access in the host
    // and let its broker supply the current snapshot without forcing an upstream fetch.
    function join(feed) {
        if (feed.waiting) {
            clearTimeout(feed.timer);
            feed.running = false;
        }
        void refresh(feed);
    }

    async function refresh(feed) {
        if (!ready || feed.running || suspended || destroyed) return;
        feed.running = true;
        feed.waiting = false;
        const epoch = feed.epoch;
        let data;
        try {
            data = await request("data.read", {name: feed.name});
            if (!Number.isFinite(data.retry_after_ms)) throw new Error("Invalid broker response");
        } catch (error) {
            if (epoch !== feed.epoch) return;
            rejectReaders(feed, error);
            data = {version: 0, asOf: null, stale: true, data: null,
                error: error.message, retry_after_ms: 30000};
        }
        if (epoch !== feed.epoch) return;
        if ("version" in data) {
            for (const task of feed.readers) {
                clearTimeout(task.timer);
                task.resolve(data);
            }
            feed.readers.clear();
            const key = JSON.stringify([data.version, data.stale, data.error]);
            for (const watcher of [...feed.watchers]) {
                if (!feed.watchers.has(watcher) || watcher.key === key) continue;
                watcher.key = key;
                watcher.fn(data);
            }
        }
        if (!feed.readers.size && !feed.watchers.size) return release(feed);
        if (epoch !== feed.epoch) return;
        feed.waiting = "version" in data;
        if (feed.waiting && (feed.readers.size || [...feed.watchers].some(watcher => !watcher.key))) {
            // New reads and subscribers registered inside a callback join the next delivery.
            feed.running = false;
            void refresh(feed);
            return;
        }
        feed.timer = setTimeout(() => {
            feed.running = false;
            void refresh(feed);
        }, Math.min(2147483647, Math.max(250, data.retry_after_ms)));
    }

    async function read(name, ...extra) {
        if (extra.length) throw new Error("Unsupported data arguments");
        if (context?.preview) throw new Error("Data unavailable in preview");
        if (!ready) throw new Error("Call this method from multplx.on('ready', ...) after initialization");
        const feed = source(name);
        if (feed.readers.size >= 8) throw new Error("Too many data requests");
        // Allow two 30-second MCP phases for Jira, or one 20-second HTTP
        // fetch for other feeds, plus native transport and scheduling.
        const deadline = name === "jira.assigned" ? 90000 : 45000;
        return new Promise((resolve, reject) => {
            const task = {resolve, reject, timer: setTimeout(() => {
                feed.readers.delete(task);
                reject(new Error("Data request timed out"));
                release(feed);
            }, deadline)};
            feed.readers.add(task);
            join(feed);
        });
    }

    function subscribe(name, fn, ...extra) {
        if (extra.length) throw new Error("Unsupported data arguments");
        if (typeof fn !== "function") throw new Error("Invalid widget listener");
        const feed = source(name);
        if (feed.watchers.size >= 32) throw new Error("Too many subscriptions");
        const watcher = {fn};
        feed.watchers.add(watcher);
        join(feed);
        return () => {
            feed.watchers.delete(watcher);
            release(feed);
        };
    }

    function named(expected) {
        return async (name, ...extra) => {
            if (extra.length || (name !== expected && !(expected === "nba.liveScores" && isPublic(name))))
                throw new Error("Unsupported operation");
            return read(name);
        };
    }

    function load() {
        loaded = true;
        void start().catch(fail);
    }

    async function start() {
        if (!loaded || !context || started || destroyed) return;
        started = true;
        emit("mount");
        await initialize?.(context);
        if (destroyed) return;
        clearTimeout(deadline);
        // Offscreen previews may have throttled rendering callbacks.
        await new Promise(resolve => {
            paint = requestAnimationFrame(resolve);
            deadline = setTimeout(resolve, 100);
        });
        cancelAnimationFrame(paint);
        clearTimeout(deadline);
        if (!destroyed) {
            // Native acceptance must precede any writes or side effects.
            deadline = setTimeout(fail, 10000);
            send("ready");
        }
    }

    function receive({data}) {
        const message = JSON.parse(data);
        if (destroyed) return;
        if (message.event === "ping") return send("pong");
        if (message.event === "ready") {
            clearTimeout(deadline);
            ready = true;
            emit("ready");
            for (const feed of feeds.values()) void refresh(feed);
        } else if (message.event === "storage") {
            if (!ready || suspended || context.preview) return;
            for (const fn of [...storageListeners]) {
                if (storageListeners.has(fn)) fn(message.revision);
            }
        } else if (message.context) {
            context = Object.freeze(message.context);
            document.documentElement.dataset.theme = context.theme;
            document.documentElement.style.colorScheme = context.theme;
            if (started) emit("change");
            else void start().catch(fail);
        } else if (message.event === "suspend") {
            suspended = true;
            stop();
            emit("suspend");
        } else if (message.event === "resume") {
            suspended = false;
            emit("resume");
            for (const feed of feeds.values()) void refresh(feed);
        } else {
            const task = pending.get(message.id);
            if (!task) return;
            pending.delete(message.id);
            clearTimeout(task.timer);
            if (!message.error) return task.resolve(message.value);
            const error = new Error(message.error);
            if (task.method === "storage.write" && message.code === "storage_conflict") {
                error.code = "storage_conflict";
                conflicts.add(error);
            }
            task.reject(error);
        }
    }

    const sdk = Object.freeze({
        get surface() { return context?.surface; },
        get theme() { return context?.theme; },
        get preview() { return context?.preview ?? true; },
        initialize(fn) {
            if (started || initialize || typeof fn !== "function")
                throw new Error("Register one initializer before load");
            initialize = fn;
        },
        on,
        storage: Object.freeze({
            onChange,
            read: () => request("storage.read"),
            write: (expected_revision, value) => request("storage.write", {expected_revision, value})
        }),
        data: Object.freeze({read, subscribe}),
        http: Object.freeze({get: named("nba.liveScores")}),
        mcp: Object.freeze({call: named("jira.assigned")}),
        cli: Object.freeze({run: named("git.changes")}),
        workspace: Object.freeze({summary: () => read("workspace.summary")}),
        agent: Object.freeze({draft: text => request("agent.draft", {text})}),
        notifications: Object.freeze({propose: text => request("notifications.propose", {text})}),
        window: Object.freeze({open: () => request("window.open")})
    });
    Object.defineProperty(globalThis, "multplx", {value: sdk});
    window.addEventListener("load", load);
    window.addEventListener("error", fail);
    window.addEventListener("unhandledrejection", unhandled);
    window.addEventListener("pagehide", destroy);
    port.onmessage = receive;
    port.onmessageerror = fail;
    deadline = setTimeout(fail, 10000);
    parent.postMessage(challenge, "*", [channel.port2]);
})();
