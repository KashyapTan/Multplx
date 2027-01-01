import test from "node:test";
import assert from "node:assert/strict";
import { fixture, plan, settle } from "./harness.mjs";

const ok = value => ({ok: true, value});
const kinds = f => f.messages.map(message => message.type);
const calls = f => f.messages.filter(message => message.type === "request");

test("same handle resizes in place, asynchronous initialization gates preview and challenge is one-use", async () => {
    const item = plan("a", true);
    const f = fixture([item], () => ok({revision: 2, value: "text"}));
    const frame = f.frames[0];
    assert.equal(frame.attrs.sandbox, "allow-scripts");
    assert.equal(frame.attrs["aria-label"], item.title);
    for (const [source, key, origin] of [[{}, item.challenge], [frame.contentWindow, "wrong"],
        [frame.contentWindow, item.challenge, "https://example.org"]]) {
        const spy = {close() {}, postMessage() { assert.fail("unexpected connection"); }};
        f.handshake(source, key, spy, origin);
        assert.equal(spy.onmessage, undefined);
    }
    const child = f.child();
    const {widget} = child;
    const events = [];
    for (const event of ["mount", "change", "ready", "destroy"]) widget.on(event, () => events.push(event));
    let finish;
    widget.initialize(async context => {
        assert.equal(context.preview, true);
        assert.equal((await widget.storage.read()).value, "text");
        await assert.rejects(widget.storage.write(2, "later"), /read-only/);
        await assert.rejects(widget.agent.draft("hi"), /read-only/);
        await assert.rejects(widget.data.read("git.changes"), /preview/);
        await new Promise(resolve => finish = resolve);
    });
    assert.throws(() => widget.initialize(() => {}), /one initializer/);
    const spy = {close() {}};
    f.handshake(frame.contentWindow, item.challenge, spy);
    assert.equal(spy.onmessage, undefined);
    assert.equal(child.script.dataset.challenge, undefined);
    child.load();
    await f.advance(120);
    assert.deepEqual(kinds(f), ["request"]);
    finish();
    await f.advance(16);
    assert.deepEqual(kinds(f), ["request", "ready"]);
    await f.advance(150);
    assert.deepEqual(kinds(f), ["request", "ready", "heartbeat"]);
    assert.equal(f.api.render([{...item, width: 360, context: {...item.context, theme: "dark"}}]), true);
    await settle();
    assert.equal(f.frames.length, 1);
    assert.equal(frame.style.width, "360px");
    assert.equal(widget.theme, "dark");
    assert.equal(child.root.dataset.theme, "dark");
    f.api.dispose();
    assert.deepEqual(events, ["mount", "ready", "change", "destroy"]);
    assert.equal(f.window.handlers.size + child.window.handlers.size + f.tasks.size, 0);
    assert.equal(f.api.render([]), false);
});

test("failed initialization, runtime errors and unexpected second navigation invalidate a mount", async () => {
    for (const cause of ["init", "error", "unhandledrejection", "navigation"]) {
        const f = fixture();
        const child = f.child();
        if (cause === "init") child.widget.initialize(async () => { throw new Error("private"); });
        child.load();
        await f.advance(16);
        if (cause === "navigation") {
            f.frames[0].onload();
            f.frames[0].onload();
        } else if (cause !== "init") child.window.dispatch(cause);
        await f.advance(6000);
        assert.deepEqual(kinds(f), cause === "init" ? ["error"] : ["ready", "error"]);
        assert.equal(JSON.stringify(f.messages).includes("private"), false);
        assert.equal(f.frames[0].removed, true);
    }
});

test("identity is bound to the frame, stale replies and outstanding calls die with it", async () => {
    const items = [plan(), plan("b")];
    let finish;
    const f = fixture(items, message => message.type === "request" ?
        new Promise(resolve => finish = resolve) : ok(null));
    const a = f.child(), b = f.child(1);
    a.load();
    b.load();
    await f.advance(16);
    const request = a.widget.storage.write(7, {handle: "b", amount: 0.125});
    await settle();
    assert.deepEqual(calls(f), [{handle: "a", type: "request", request: {
        method: "storage.write", args_json: '{"expected_revision":7,"value":{"handle":"b","amount":0.125}}'
    }}]);
    f.api.render([items[1]]);
    await assert.rejects(request, /inactive/);
    finish(ok("stale"));
    await f.advance(5000);
    assert.equal(f.messages.at(-1).type, "heartbeat");
    assert.equal(f.messages.at(-1).handle, "b");
    assert.equal(f.frames[1].removed, undefined);
    f.api.dispose();
    assert.equal(f.tasks.size, 0);
});

test("subscription and read coalesce broker retries and pause across lifecycle changes", async () => {
    let reads = 0;
    const f = fixture([plan()], ({type}) => type !== "request" ? ok(null) : ok(++reads === 1 ?
        {retry_after_ms: 500} : {
            version: 1, stale: reads > 3, asOf: 1704067200000,
            data: {date: "2023-12-31", readings: []}, retry_after_ms: 2000
        }));
    const {widget, load} = f.child();
    load();
    await f.advance(16);
    const changes = [];
    const unsubscribe = widget.data.subscribe("public.readings", result => changes.push(result.stale));
    const initial = widget.http.get("public.readings");
    await f.advance(499);
    assert.equal(reads, 1);
    await f.advance(1);
    assert.equal((await initial).version, 1);
    await f.advance(2000);
    assert.deepEqual(changes, [false]);
    f.api.event("a", "suspend");
    await f.advance(8000);
    assert.equal(reads, 3);
    await assert.rejects(widget.storage.read(), /inactive/);
    f.api.event("a", "resume");
    await settle();
    assert.deepEqual(changes, [false, true]);
    unsubscribe();
    await f.advance(7000);
    assert.equal(reads, 4);
    f.api.dispose();
    assert.equal(f.tasks.size, 0);
});

test("missing setup returns an unavailable snapshot and a live view can read again", async () => {
    const snapshots = ["unavailable", "project", "unavailable"].map(reason => ({
        version: 0, asOf: null, stale: true, data: null, error: "No data", reason, retry_after_ms: 30000
    }));
    const f = fixture([plan()], ({request}) => request
        ? ok(snapshots.shift() ?? {version: 1, asOf: 1, stale: false, data: {readings: []}, retry_after_ms: 300000})
        : ok(null));
    const {widget, load} = f.child();
    load();
    await f.advance(16);
    for (const [name, reason] of [["public.weather", "unavailable"], ["git.changes", "project"],
        ["public.readings", "unavailable"]]) {
        const result = await widget.data.read(name);
        assert.equal(result.version, 0);
        assert.equal(result.data, null);
        assert.equal(result.reason, reason);
    }
    const recovered = await widget.http.get("public.readings");
    assert.equal(recovered.data.readings.length, 0);
    assert.equal(recovered.reason, undefined);
    assert.deepEqual(kinds(f), ["ready", "request", "request", "request", "request"]);
    f.api.dispose();
    assert.equal(f.tasks.size, 0);
});

test("retired source names reach only the host's declaration check, never an HTTP alias", async () => {
    const f = fixture([plan()], ({request}) => {
        if (!request) return ok(null);
        return JSON.parse(request.args_json).name === "archive.dailyReport"
            ? ok({version: 0, stale: true, data: null, asOf: null, reason: "unavailable", retry_after_ms: 300000})
            : {ok: false, error: "Unknown operation"};
    });
    const {widget, load} = f.child();
    load();
    await f.advance(16);
    for (const name of ["https://example.org", "run", "a.b.c", "public.BadName", "public." + "x".repeat(33),
        "archive." + "X".repeat(64), "", true, {name: "public.readings"}]) {
        await assert.rejects(widget.data.read(name), /Unknown/);
        assert.throws(() => widget.data.subscribe(name, () => {}), /Unknown/);
    }
    await assert.rejects(widget.http.get("archive.dailyReport"), /Unsupported/);
    await assert.rejects(widget.data.read("archive.dailyReport", {args: {}}), /Unsupported/);
    assert.equal(calls(f).length, 0);
    const retired = await widget.data.read("archive.dailyReport");
    assert.equal(retired.data, null);
    assert.equal(retired.reason, "unavailable");
    await assert.rejects(widget.data.read("unknown.report"), /Unknown operation/);
    assert.deepEqual(calls(f).map(m => m.request), [
        {method: "data.read", args_json: '{"name":"archive.dailyReport"}'},
        {method: "data.read", args_json: '{"name":"unknown.report"}'}
    ]);
    f.api.dispose();
    assert.equal(f.tasks.size, 0);
});

test("opaque named methods, user proposals and storage errors propagate without ambient calls", async () => {
    const f = fixture([plan()], ({request}) => {
        if (!request) return ok(null);
        if (request.method === "storage.write") return {ok: false, error: "Revision conflict"};
        if (request.method === "data.read") return ok({version: 1, retry_after_ms: 8000});
        return ok({accepted: false});
    });
    const {widget, load} = f.child();
    load();
    await f.advance(16);
    await assert.rejects(widget.http.get("https://example.org"), /Unsupported/);
    await assert.rejects(widget.cli.run("git push"), /Unsupported/);
    await assert.rejects(widget.http.get("public.readings", {query: "extra"}), /Unsupported/);
    await assert.rejects(widget.data.read("public.Bad Name"), /Unknown/);
    await assert.rejects(widget.storage.write(0, "🐬".repeat(35000)), /128 KiB/);
    await assert.rejects(widget.storage.write(0, JSON.parse("[".repeat(30) + "]".repeat(30))), /unavailable/);
    assert.equal(calls(f).length, 0);
    await assert.rejects(widget.storage.write(0, {color: 2}), /Revision conflict/);
    await widget.data.read("public.readings");
    await widget.cli.run("git.changes");
    await widget.workspace.summary();
    await widget.http.get("public.weather");
    assert.equal((await widget.window.open()).accepted, false);
    await widget.agent.draft("question");
    await widget.notifications.propose("ready");
    assert.deepEqual(calls(f).slice(1).map(({request}) => [request.method, JSON.parse(request.args_json)]), [
        ["data.read", {name: "public.readings"}], ["data.read", {name: "git.changes"}],
        ["data.read", {name: "workspace.summary"}], ["data.read", {name: "public.weather"}],
        ["window.open", {}], ["agent.draft", {text: "question"}], ["notifications.propose", {text: "ready"}]
    ]);
    f.api.dispose();
});

test("host stalls remain bounded", async () => {
    const f = fixture([plan()], ({type}) => type === "request" ? new Promise(() => {}) : ok(null));
    const {widget, load} = f.child();
    load();
    await f.advance(16);
    const attempts = Array.from({length: 8}, () => assert.rejects(widget.storage.read(), /timed out/));
    await assert.rejects(widget.storage.read(), /Too many/);
    await f.advance(10000);
    await Promise.all(attempts);
    await assert.rejects(widget.storage.read(), /Too many/);
    assert.equal(calls(f).length, 8);
    f.api.dispose();
    assert.equal(f.tasks.size, 0);
});

test("new readers during the public feed delay recheck the host and coalesce without a five-minute wait", async () => {
    const f = fixture([plan()], () => ok({version: 1, data: {}, stale: false, retry_after_ms: 300000}));
    const {widget, load} = f.child();
    load();
    await f.advance(16);
    let fromCallback;
    const stop = widget.data.subscribe("public.forecast", () => {
        fromCallback = widget.http.get("public.forecast");
    });
    await settle();
    assert.equal((await fromCallback).version, 1);
    const results = [];
    const second = widget.data.subscribe("public.forecast", result => results.push(result.version));
    const next = await widget.data.read("public.forecast");
    assert.equal(next.version, 1);
    assert.deepEqual(results, [1]);
    await f.advance(60000);
    assert.equal(calls(f).length, 3);
    await assert.rejects(widget.http.get("public.forecast", {query: "extra"}), /Unsupported/);
    stop();
    second();
    f.api.dispose();
    assert.equal(f.tasks.size, 0);
});

test("an initializer that never finishes cannot send ready", async () => {
    const f = fixture([plan("a", true)]);
    const {widget, load} = f.child();
    widget.initialize(() => new Promise(() => {}));
    load();
    await f.advance(10000);
    assert.deepEqual(kinds(f), ["error"]);
    assert.equal(f.tasks.size, 0);
});

test("the shell independently enforces preview policy, size, identity and response liveness", async () => {
    const item = plan("preview", true);
    const f = fixture([item]);
    const replies = [];
    const port = {postMessage: raw => replies.push(JSON.parse(raw)), close() {}};
    f.handshake(f.frames[0].contentWindow, item.challenge, port);
    const send = data => port.onmessage({data: JSON.stringify(data)});
    await send({id: 1, method: "storage.write", args: {expected_revision: 0, value: true}});
    await send({id: 2, method: "agent.draft", args: {text: "hello"}});
    await send({id: 3, method: "other", args: {}});
    assert.ok(replies.slice(1).every(result => result.error));
    assert.equal(calls(f).length, 0);
    await send({id: 4, handle: "different", token: "fake", method: "storage.read", args: {}});
    assert.deepEqual(calls(f), [{handle: item.handle, type: "request",
        request: {method: "storage.read", args_json: "{}"}}]);
    await port.onmessage({data: "ready"});
    await f.advance(500);
    assert.equal(replies.at(-1).event, "ping");
    assert.deepEqual(kinds(f), ["request", "ready"]);
    await send({id: 5, method: "storage.read", args: {text: "💥".repeat(40000)}});
    assert.deepEqual(kinds(f), ["request", "ready", "error"]);
    assert.equal(f.frames[0].removed, true);
});

test("caught early reads are diagnosed at startup without making a host request", async () => {
    for (const preview of [false, true]) {
        const f = fixture([plan("feed", preview)]);
        const {widget, load} = f.child();
        widget.initialize(async () => {
            for (let i = 0; i < 2; i++)
                await assert.rejects(widget.http.get("public.readings"), /ready|preview/);
            await assert.rejects(widget.data.read("untrusted/extra"), /ready|preview/);
            if (!preview) {
                for (let i = 0; i < 12; i++)
                    await assert.rejects(widget.data.read("public.other" + i), /ready/);
            }
        });
        load();
        await f.advance(16);
        assert.deepEqual(kinds(f), ["ready"]);
        assert.deepEqual(f.messages[0].earlyReads, preview ? undefined :
            ["public.readings", ...Array.from({length: 7}, (_, i) => "public.other" + i)]);
        f.api.dispose();
        assert.equal(f.tasks.size, 0);
    }
});

test("the ready acknowledgement gates live effects and subscriptions without blocking initialization", async () => {
    let acknowledge, readyEvents = 0, snapshots = 0;
    const f = fixture([plan()], ({type, request}) => {
        if (type === "ready") return new Promise(resolve => acknowledge = resolve);
        return request?.method === "data.read" ? ok({
            version: 1, stale: false, asOf: 1704067200000,
            data: {date: "2023-12-31", readings: []}, retry_after_ms: 500
        }) : ok(null);
    });
    const {widget, load} = f.child();
    widget.initialize(async () => {
        await widget.storage.read();
        widget.data.subscribe("public.readings", () => snapshots++);
        await assert.rejects(widget.data.read("public.readings"), /multplx.on.*ready/);
        await assert.rejects(widget.workspace.summary(), /multplx.on.*ready/);
        await assert.rejects(widget.storage.write(0, {}), /multplx.on.*ready/);
        await assert.rejects(widget.window.open(), /multplx.on.*ready/);
    });
    widget.on("ready", async () => {
        readyEvents++;
        await widget.storage.write(0, {value: 1});
    });
    load();
    await f.advance(1000);
    assert.deepEqual(kinds(f), ["request", "ready"]);
    assert.equal(readyEvents + snapshots, 0);
    // The public subscription recovers at startup. Only the direct read
    // with no subscriber is still waiting for a live request.
    assert.deepEqual(f.messages[1].earlyReads, ["workspace.summary"]);
    await assert.rejects(widget.agent.draft("draft"), /multplx.on.*ready/);
    acknowledge(ok(null));
    await settle();
    assert.equal(readyEvents, 1);
    assert.equal(snapshots, 1);
    assert.deepEqual(calls(f).map(m => m.request.method), ["storage.read", "storage.write", "data.read"]);
    f.api.dispose();
});

test("failed, timed out and superseded ready acknowledgements cannot start work", async () => {
    for (const mode of ["failed", "timeout", "unmounted"]) {
        let acknowledge;
        const f = fixture([plan()], ({type}) => type === "ready" ?
            new Promise(resolve => acknowledge = resolve) : ok(null));
        const {widget, load} = f.child();
        widget.initialize(() => { widget.data.subscribe("public.readings", () => assert.fail()); });
        widget.on("ready", () => assert.fail("stale acceptance"));
        load();
        await f.advance(20);
        if (mode === "unmounted") f.api.render([]);
        if (mode === "timeout") await f.advance(10000);
        acknowledge(mode === "failed" ? {ok: false, error: "Rejected"} : ok(null));
        await f.advance(10000);
        assert.deepEqual(kinds(f), mode === "unmounted" ? ["ready"] : ["ready", "error"]);
        assert.equal(f.frames[0].removed, true);
        assert.equal(f.tasks.size, 0);
    }
});

for (const [handle, size] of [
    ["test-handle", 180357],
    ["ABCD1234-1111-4222-8333-000000000000", 180382]
]) test("a 90187-byte storage write survives a " + size + "-byte escaped WK request and readback", async () => {
    const document = '"'.repeat(44 * 1024);
    let storage = {revision: 0, value: null};
    const delivered = [];
    const f = fixture([plan(handle)], ({request}, raw) => {
        if (!request) return ok(null);
        delivered.push(raw);
        if (request.method === "storage.write") {
            const {expected_revision, value} = JSON.parse(request.args_json);
            assert.equal(expected_revision, storage.revision);
            storage = {revision: expected_revision + 1, value};
        }
        return ok(storage);
    });
    const {widget, load} = f.child();
    let completion;
    widget.on("ready", () => completion = widget.storage.write(0, document));
    load();
    await f.advance(16);
    assert.equal(Buffer.byteLength(f.portMessages[1]), 90187);
    assert.equal(Buffer.byteLength(delivered[0]), size);
    assert.equal((await completion).value, document);
    assert.equal((await widget.storage.read()).value, document);
    assert.equal(storage.revision, 1);
    assert.equal(delivered.length, 2);
    f.api.dispose();
});

test("extra envelope room cannot enlarge the logical response", async () => {
    let length = 128 * 1024 - 2;
    const f = fixture([plan()], ({request}) => ok(request ? "x".repeat(length) : null));
    const {widget, load} = f.child();
    load();
    await f.advance(16);
    assert.equal((await widget.storage.read()).length, length);
    length++;
    await assert.rejects(widget.storage.read(), /failed/);
    length = 257 * 1024;
    await assert.rejects(widget.storage.read(), /failed/);
    f.api.dispose();
});

test("live shell checks the activation gate even if a child bypasses its SDK", async () => {
    let acknowledge;
    const item = plan();
    const f = fixture([item], ({type}) => type === "ready" ?
        new Promise(resolve => acknowledge = resolve) : ok(null));
    const replies = [];
    const port = {postMessage: raw => replies.push(JSON.parse(raw)), close() {}};
    f.handshake(f.frames[0].contentWindow, item.challenge, port);
    const waiting = port.onmessage({data: "ready"});
    let id = 0;
    const send = method => port.onmessage({data: JSON.stringify({id: ++id, method, args: {}})});
    for (const method of ["storage.write", "data.read", "agent.draft", "window.open", "notifications.propose"]) {
        await send(method);
        assert.match(replies.at(-1).error, /unavailable/);
    }
    assert.equal(calls(f).length, 0);
    await send("storage.read");
    acknowledge(ok(null));
    await waiting;
    assert.equal(replies.at(-1).event, "ready");
    await send("data.read");
    assert.deepEqual(calls(f).map(m => m.request.method), ["storage.read", "data.read"]);
    f.api.dispose();
});

test("coalesced one-shot reads cover native transit and a slow public feed", async () => {
    let polls = 0, finish;
    const f = fixture([plan()], ({request}) => {
        if (!request) return ok(null);
        if (++polls === 1) return new Promise(resolve => finish = resolve);
        if (polls <= 45) return ok({retry_after_ms: 500});
        return ok({version: 4, data: {readings: []}, stale: false, retry_after_ms: 300000});
    });
    const {widget, load} = f.child();
    load();
    await f.advance(16);
    const result = Promise.all([widget.http.get("public.readings"), widget.data.read("public.readings")]);
    await f.advance(19500);
    assert.equal(polls, 1);
    finish(ok({retry_after_ms: 500}));
    await f.advance(22500);
    const [first, second] = await result;
    assert.equal(first.version, 4);
    assert.equal(first, second);
    await f.advance(10000);
    assert.equal(polls, 46);
    f.api.dispose();
    assert.equal(f.tasks.size, 0);
});

test("one-shot broker waits and transport stalls are bounded without automatic replay", async () => {
    for (const stalled of [false, true]) {
        const f = fixture([plan()], ({request}) => {
            if (!request) return ok(null);
            return stalled ? new Promise(() => {}) : ok({retry_after_ms: 1000});
        });
        const {widget, load} = f.child();
        load();
        await f.advance(16);
        const error = assert.rejects(widget.http.get("public.weather"),
            stalled ? /Host request timed out/ : /Data request timed out/);
        await f.advance(stalled ? 25000 : 45000);
        await error;
        const count = calls(f).length;
        assert.equal(count, stalled ? 1 : 45);
        await f.advance(120000);
        assert.equal(calls(f).length, count);
        f.api.dispose();
        assert.equal(f.tasks.size, 0);
    }
});
