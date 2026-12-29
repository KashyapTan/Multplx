import { readFileSync } from "node:fs";
import { runInNewContext } from "node:vm";

const asset = name => readFileSync(new URL("../../../macos/Sources/Multplx/Resources/" + name, import.meta.url), "utf8");
const shell = asset("WidgetShell.js");
const sdk = asset("WidgetSDK.js");
export const settle = () => new Promise(resolve => setImmediate(resolve));

function target() {
    const handlers = new Map();
    return {
        handlers,
        addEventListener: (name, fn) => handlers.set(name, fn),
        removeEventListener: name => handlers.delete(name),
        dispatch: (name, data) => handlers.get(name)?.(data)
    };
}

class Channel {
    constructor() {
        this.port1 = this.port();
        this.port2 = this.port();
    }

    port() {
        const endpoint = {
            close: () => endpoint.closed = true,
            postMessage: data => {
                endpoint.record?.(data);
                const peer = endpoint === this.port1 ? this.port2 : this.port1;
                queueMicrotask(() => {
                    if (!peer.closed) peer.onmessage?.({data});
                });
            }
        };
        return endpoint;
    }
}

export function plan(handle = "a", preview = false) {
    return { handle, url: "widget://child/" + handle, challenge: "key-" + handle, title: "Example",
        x: 2, y: 3, width: 240, height: 180, context: { preview, surface: "widget", theme: "light" } };
}

// Deterministic message and clock fixture. Only the two shipped scripts run here.
export function fixture(items = [plan()], host = () => ({ok: true, value: null})) {
    const frames = [], messages = [], portMessages = [], tasks = new Map();
    let counter = 0, now = 0;
    function setTimeout(fn, ms) {
        tasks.set(++counter, {fn, due: now + ms});
        return counter;
    }
    const clearTimeout = id => tasks.delete(id);
    const globals = {setTimeout, clearTimeout, performance: {now: () => now}, TextEncoder,
        requestAnimationFrame: fn => setTimeout(fn, 16), cancelAnimationFrame: clearTimeout};
    const window = target();
    const document = {
        createElement: () => ({
            style: {}, contentWindow: {}, attrs: {},
            setAttribute(key, value) { this.attrs[key] = value; },
            remove() { this.contentWindow.dispatch?.("pagehide"); this.removed = true; }
        }),
        documentElement: {style: {}},
        body: {style: {}, appendChild: frame => frames.push(frame)}
    };
    const postMessage = async raw => {
        const message = JSON.parse(raw);
        messages.push(message);
        return JSON.stringify(await host(message, raw));
    };
    const api = runInNewContext(shell + "\nmultplx", {
        window, document, ...globals, webkit: {messageHandlers: {multplx: {postMessage}}}
    });
    api.render(items);
    const handshake = (source, data, port, origin = "null") =>
        window.dispatch("message", {origin, source, data, ports: [port]});
    function child(index = 0, elements = {}, platform = {}) {
        const frame = frames[index];
        const childWindow = Object.assign(frame.contentWindow, target());
        const script = {dataset: { challenge: items[index].challenge }, removeAttribute() { delete this.dataset.challenge; }};
        const root = {dataset: {}, style: {}};
        const context = {
            ...globals, ...platform,
            MessageChannel: class extends Channel {
                constructor() {
                    super();
                    this.port1.record = raw => portMessages.push(raw);
                }
            }, window: childWindow,
            parent: {postMessage: (data, _, [port]) => handshake(childWindow, data, port)},
            document: {documentElement: root, currentScript: script, ...elements}
        };
        const widget = runInNewContext(sdk + "\nmultplx", context);
        return {widget, root, script, window: childWindow, load: () => childWindow.dispatch("load"),
            run: code => runInNewContext(code, context)};
    }
    async function advance(ms) {
        await settle();
        const end = now + ms;
        for (;;) {
            const [next] = [...tasks.entries()].sort((a, b) => a[1].due - b[1].due);
            if (!next || next[1].due > end) break;
            tasks.delete(next[0]);
            now = next[1].due;
            next[1].fn();
            await settle();
        }
        now = end;
    }
    return {api, child, handshake, frames, tasks, messages, portMessages, advance, window};
}
