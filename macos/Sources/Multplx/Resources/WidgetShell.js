// App-owned main-frame script. Only this isolated world can reach the native handler.
(() => {
    "use strict";
    const mounts = new Map();
    const bytes = new TextEncoder();
    // The native envelope carries args_json as a string. Quotes and backslashes
    // can double its encoded size. Keep the logical port limit independent.
    const logicalLimit = 128 * 1024;
    const envelopeLimit = 2 * logicalLimit + 1024;
    const allowed = new Set(["storage.read", "storage.write", "data.read",
        "agent.draft", "window.open", "notifications.propose"]);
    let disposed = false;
    document.documentElement.style.cssText = document.body.style.cssText =
        "overflow:hidden;background:transparent;margin:0";

    function post(mount, type, request, earlyReads) {
        const payload = JSON.stringify({handle: mount.handle, type, request, earlyReads});
        if (bytes.encode(payload).length > envelopeLimit) throw new Error("Request too large");
        return webkit.messageHandlers.multplx.postMessage(payload);
    }

    function remove(mount) {
        mounts.delete(mount.handle);
        clearTimeout(mount.timer);
        mount.port?.close();
        mount.frame.onload = null;
        mount.frame.remove();
    }

    function fail(mount) {
        if (mounts.get(mount.handle) !== mount) return;
        remove(mount);
        void post(mount, "error").catch(() => {});
    }

    function send(mount, message) {
        mount.port.postMessage(JSON.stringify(message));
    }

    function withinDepth(value, depth = 0) {
        if (depth > 24) return false;
        return !value || typeof value !== "object" ||
            Object.values(value).every(child => withinDepth(child, depth + 1));
    }

    async function call(mount, message) {
        const {id, method, args} = message;
        if (!Number.isSafeInteger(id) || id <= mount.last) throw new Error();
        mount.last = id;
        if (!withinDepth(message) || !allowed.has(method) ||
            ((!mount.ready || mount.context.preview) && method !== "storage.read") ||
            mount.suspended || !args || typeof args !== "object" || Array.isArray(args)) {
            send(mount, {id, error: "Operation unavailable on this surface"});
            return;
        }
        const args_json = JSON.stringify(args);
        if (bytes.encode(args_json).length > logicalLimit) {
            send(mount, {id, error: "Widget arguments exceed 128 KiB"});
            return;
        }
        const now = performance.now();
        if (now - mount.start >= 1000) {
            mount.start = now;
            mount.calls = 0;
        }
        if (mount.pending >= 8 || ++mount.calls > 24) {
            send(mount, {id, error: "Too many widget requests"});
            return;
        }
        // Only the trusted mount supplies identity. Never merge child keys into the envelope.
        const epoch = mount.epoch;
        mount.pending++;
        let reply;
        try {
            const raw = await post(mount, "request", {method, args_json});
            if (typeof raw !== "string" || raw.length > envelopeLimit || bytes.encode(raw).length > envelopeLimit)
                throw new Error();
            const result = JSON.parse(raw);
            if (result.ok === true && bytes.encode(JSON.stringify(result.value)).length > logicalLimit)
                throw new Error();
            reply = result.ok === true ? {id, value: result.value} :
                {id, error: typeof result.error === "string" && result.error.slice(0, 256) || "Request denied"};
            if (method === "storage.write" && result.ok === false && result.code === "storage_conflict")
                reply.code = "storage_conflict";
        } catch {
            reply = {id, error: "Host request failed"};
        } finally {
            mount.pending--;
        }
        if (mounts.get(mount.handle) === mount && epoch === mount.epoch) send(mount, reply);
    }

    function ping(mount) {
        if (mounts.get(mount.handle) !== mount) return;
        mount.awaitingPong = true;
        send(mount, {event: "ping"});
    }

    async function pulse(mount) {
        if (mounts.get(mount.handle) !== mount) return;
        try {
            await post(mount, "heartbeat");
            if (!mount.context.preview && mounts.get(mount.handle) === mount)
                mount.timer = setTimeout(() => ping(mount), 5000);
        } catch {
            fail(mount);
        }
    }

    async function receive(mount, raw) {
        if (mounts.get(mount.handle) !== mount) return;
        if (raw === "pong" && mount.awaitingPong) {
            mount.awaitingPong = false;
            return pulse(mount);
        }
        if (raw === "error") return fail(mount);
        if ((raw === "ready" || raw?.type === "ready") && !mount.announced) {
            const early = raw?.earlyReads;
            if (raw !== "ready" && (mount.context.preview || !Array.isArray(early) ||
                early.length < 1 || early.length > 8 || early.some(name =>
                    typeof name !== "string" || !/^[a-z][a-z0-9-]{0,31}\.[a-z][a-zA-Z0-9-]{0,31}$/.test(name))))
                return fail(mount);
            mount.announced = true;
            const ack = JSON.parse(await post(mount, "ready", undefined, early));
            if (mounts.get(mount.handle) !== mount) return;
            if (ack?.ok !== true) return fail(mount);
            mount.ready = true;
            send(mount, {event: "ready"});
            notifyStorage(mount);
            mount.timer = setTimeout(() => ping(mount), mount.context.preview ? 150 : 5000);
        } else if (typeof raw === "string" && raw.length <= logicalLimit && bytes.encode(raw).length <= logicalLimit) {
            await call(mount, JSON.parse(raw));
        } else {
            fail(mount);
        }
    }

    function connect(event) {
        if (event.origin !== "null" || event.ports.length !== 1 || typeof event.data !== "string") return;
        for (const mount of mounts.values()) {
            if (mount.port || event.source !== mount.frame.contentWindow || event.data !== mount.challenge)
                continue;
            mount.port = event.ports[0];
            mount.port.onmessage = e => receive(mount, e.data).catch(() => fail(mount));
            mount.port.onmessageerror = () => fail(mount);
            send(mount, {context: mount.context});
            if (mount.suspended) send(mount, {event: "suspend"});
            return;
        }
        event.ports[0].close();
    }
    window.addEventListener("message", connect);

    function create({handle, challenge, url, title, context}) {
        const frame = document.createElement("iframe");
        frame.setAttribute("sandbox", "allow-scripts");
        frame.referrerPolicy = "no-referrer";
        frame.title = title;
        frame.setAttribute("aria-label", title);
        frame.style.cssText = "position:absolute;border:0;display:block;background:transparent";
        const mount = {handle, challenge, url, frame, context, start: 0, epoch: 0,
            last: 0, pending: 0, calls: 0, revision: 0, notified: 0};
        mounts.set(handle, mount);
        frame.onload = () => {
            if (mount.loaded) fail(mount);
            mount.loaded = true;
        };
        frame.src = url;
        document.body.appendChild(frame);
        return mount;
    }

    function render(items) {
        if (disposed || new Set(items.map(item => item.handle)).size !== items.length) return false;
        for (const mount of mounts.values()) {
            if (!items.some(item => item.handle === mount.handle)) remove(mount);
        }
        for (const item of items) {
            const mount = mounts.get(item.handle) ?? create(item);
            if (mount.challenge !== item.challenge || mount.url !== item.url ||
                mount.context.preview !== item.context.preview) return false;
            const {x, y, width, height, context} = item;
            Object.assign(mount.frame.style, {left: x + "px", top: y + "px",
                width: width + "px", height: height + "px"});
            if (context.theme !== mount.context.theme || context.surface !== mount.context.surface) {
                mount.context = context;
                if (mount.port) send(mount, {context});
            }
        }
        return true;
    }

    // A sibling may save before the ready reply arrives, or while this view is hidden.
    function notifyStorage(mount) {
        if (!mount.ready || mount.suspended || mount.revision <= mount.notified) return;
        send(mount, {event: "storage", revision: mount.revision});
        mount.notified = mount.revision;
    }

    function storageChanged(handle, revision) {
        const mount = mounts.get(handle);
        if (!mount || mount.context.preview || !Number.isSafeInteger(revision) || revision <= 0) return false;
        mount.revision = Math.max(mount.revision, revision);
        notifyStorage(mount);
        return true;
    }

    function event(handle, name) {
        const mount = mounts.get(handle);
        if (!mount || (name !== "suspend" && name !== "resume")) return false;
        const suspended = name === "suspend";
        if (suspended !== Boolean(mount.suspended)) {
            mount.suspended = suspended;
            mount.epoch++;
            if (mount.port) send(mount, {event: name});
            if (!suspended) notifyStorage(mount);
        }
        return true;
    }

    function dispose() {
        disposed = true;
        window.removeEventListener("message", connect);
        for (const mount of mounts.values()) remove(mount);
        return true;
    }

    globalThis.multplx = Object.freeze({render, event, storageChanged, dispose});
})();
