import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { fixture, plan, settle } from "./harness.mjs";

const docs = readFileSync(new URL("../README.md", import.meta.url), "utf8");
const section = docs.split("### Connect a private JSON feed")[1];
const manifest = JSON.parse(section.split("```json")[1].split("```")[0]);
const script = section.split("<script>")[1].split("</script>")[0];
const guide = readFileSync(new URL("../../../macos/Runtime/.agents/skills/multplx-extension/SKILL.md", import.meta.url), "utf8");
const name = "private.stats";
const ok = value => ({ok: true, value});
const ready = (data, version = 1) => ok({version, asOf: 1704067200000, stale: false, data, retry_after_ms: 60000});
const unavailable = ok({version: 0, asOf: null, stale: true, data: null, reason: "unavailable",
    error: "Private data unavailable.", retry_after_ms: 60000});
const requests = f => f.messages.filter(m => m.request).map(m => m.request);
const expected = {method: "data.read", args_json: JSON.stringify({name})};

// Model one host grant on one mount. An early request gets no cached result.
async function privateSchedule() {
    const attempts = [];
    let origin, permittedAt = 0;
    const f = fixture([plan()], ({request}) => {
        if (!request) return ok(null);
        const elapsed = child.run("performance.now()") - origin;
        attempts.push(elapsed);
        if (elapsed < permittedAt) return unavailable;
        permittedAt = elapsed + 60000;
        // Equal values also have equal versions, even on a new authorized read.
        return elapsed < 120000 ? ready({count: 7}) : ready({count: 8}, 2);
    });
    const child = f.child();
    child.load();
    await f.advance(16);
    origin = child.run("performance.now()");
    return {...f, attempts, data: child.widget.data};
}

test("late private reads keep their own deadlines without delaying subscribers", async () => {
    const f = await privateSchedule();
    const first = [], late = [], earlyRead = [];
    f.data.subscribe(name, snapshot => first.push(snapshot.data?.count));
    await f.advance(5000);
    f.data.subscribe(name, snapshot => late.push(snapshot.data?.count));
    f.data.read(name).then(result => earlyRead.push(result), error => earlyRead.push(error.message));
    await f.advance(15000);
    const laterRead = f.data.read(name);
    await f.advance(29999);
    assert.deepEqual(earlyRead, []);
    await f.advance(1);
    assert.deepEqual(earlyRead, ["Data request timed out"]);
    await f.advance(9999);
    assert.deepEqual(f.attempts, [0]);
    assert.deepEqual(first, [7]);
    assert.deepEqual(late, []);
    await f.advance(1);
    assert.deepEqual(f.attempts, [0, 60000]);
    assert.equal((await laterRead).data.count, 7);
    assert.deepEqual(first, [7]);
    assert.deepEqual(late, [7]);
    await f.advance(60000);
    assert.deepEqual(first, [7, 8]);
    assert.deepEqual(late, [7, 8]);
    f.api.dispose();
    assert.equal(f.tasks.size, 0);
});

test("a private watcher added inside a callback gets the next unchanged version exactly once", async () => {
    const f = await privateSchedule();
    const outer = [], inner = [];
    f.data.subscribe(name, result => {
        outer.push(result.version);
        if (outer.length === 1) f.data.subscribe(name, next => inner.push(next.version));
    });
    await f.advance(59999);
    assert.deepEqual(f.attempts, [0]);
    assert.deepEqual(inner, []);
    await f.advance(1);
    assert.deepEqual(outer, [1]);
    assert.deepEqual(inner, [1]);
    await f.advance(60000);
    assert.deepEqual(f.attempts, [0, 60000, 120000]);
    assert.deepEqual(outer, [1, 2]);
    assert.deepEqual(inner, [1, 2]);
    f.api.dispose();
});

test("resuming a private subscription respects its remaining refresh interval", async () => {
    const f = await privateSchedule();
    const changes = [];
    f.data.subscribe(name, snapshot => changes.push(snapshot.version));
    await f.advance(5000);
    f.api.event("a", "suspend");
    await f.advance(15000);
    f.api.event("a", "resume");
    await f.advance(39999);
    assert.deepEqual(f.attempts, [0]);
    await f.advance(1);
    assert.deepEqual(f.attempts, [0, 60000]);
    f.api.event("a", "suspend");
    await f.advance(65000);
    assert.deepEqual(f.attempts, [0, 60000]);
    f.api.event("a", "resume");
    await settle();
    assert.deepEqual(f.attempts, [0, 60000, 125000]);
    assert.deepEqual(changes, [1, 2]);
    f.api.dispose();
    assert.equal(f.tasks.size, 0);
});

test("the documented private feed has no endpoint and preview cannot start a read", async () => {
    assert.deepEqual(manifest.permissions, [name]);
    assert.deepEqual(manifest.privateSources, [{name, fields: ["count"]}]);
    assert.equal(manifest.sources, undefined);
    const fields = Object.keys(manifest.privateSources[0]).join(",");
    assert.ok(guide.includes(`\`{${fields}}\` entries in \`privateSources\``));
    assert.ok(guide.includes("`private.` prefix"));
    assert.ok(!guide.includes(name)); // The fixture belongs only in developer docs.
    const f = fixture([plan("p", true)]);
    const a = f.child();
    a.run(script);
    a.load();
    await f.advance(166);
    await assert.rejects(a.widget.data.read(name), /preview/);
    assert.throws(() => a.widget.data.subscribe(name, () => {}), /preview/);
    assert.deepEqual(f.messages.map(m => m.type), ["ready", "heartbeat"]);
    f.api.dispose();
});

test("live subscriptions wait for readiness, send only a name and handle unavailable data", async () => {
    let acknowledge;
    const responses = [unavailable, ready({count: 0}), ready({count: true}, 2), ready({count: 12}, 3)];
    const f = fixture([plan()], ({type}) => {
        if (type === "ready") return new Promise(done => acknowledge = done);
        return type === "request" ? responses.shift() : ok(null);
    });
    const output = {textContent: "No data"};
    const a = f.child(0, {querySelector: () => output});
    a.run(script);
    a.load();
    await f.advance(16);
    await assert.rejects(a.widget.data.read(name), /ready/);
    assert.deepEqual(requests(f), []);
    acknowledge(ok(null));
    await f.advance(59999);
    assert.deepEqual(requests(f), [expected]);
    // A missing binding also sets error. Keep a usable recovery path in that state.
    assert.equal(output.textContent, "No data · Check Settings → Secrets");
    assert.match(guide, /data === null[^\n]*\n?[^\n]*Settings > Secrets/);
    await f.advance(1);
    assert.equal(output.textContent, "0");
    await f.advance(60000);
    assert.equal(output.textContent, "No data");
    await f.advance(60000);
    assert.equal(output.textContent, "12");
    assert.deepEqual(requests(f), Array(4).fill(expected));
    f.api.dispose();
    assert.equal(f.tasks.size, 0);
});

test("private reads reject malformed names, aliases and runtime options before dispatch", async () => {
    const f = fixture([plan()], ({request}) => request ? {ok: false, error: "Denied"} : ok(null));
    const {widget, load} = f.child();
    load();
    await f.advance(16);
    for (const bad of ["private.", "private.A", "private.2a", "private.a_b", "private.a.b",
        "private." + "x".repeat(33), "private.a/b", "private.a?b", {name}]) {
        await assert.rejects(widget.data.read(bad), /Unknown/);
        assert.throws(() => widget.data.subscribe(bad, () => {}), /Unknown/);
    }
    await assert.rejects(widget.http.get(name), /Unsupported/);
    await assert.rejects(widget.cli.run(name), /Unsupported/);
    await assert.rejects(widget.data.read(name, {fields: ["other"]}), /Unsupported/);
    assert.throws(() => widget.data.subscribe(name, () => {}, {url: "https://example.org/"}), /Unsupported/);
    assert.deepEqual(requests(f), []);
    await assert.rejects(widget.data.read(name), /Denied/);
    assert.deepEqual(requests(f), [expected]);
    f.api.dispose();
});

test("private one-shot reads coalesce and late replies do not cross suspension or removal", async () => {
    const pending = [];
    const f = fixture([plan()], ({request}) => request ? new Promise(done => pending.push(done)) : ok(null));
    const {widget, load} = f.child();
    load();
    await f.advance(16);
    const together = Promise.all([widget.data.read(name), widget.data.read(name)]);
    await f.advance(18500);
    assert.equal(pending.length, 1);
    pending.shift()(ready({count: 0, available: false}));
    const [first, second] = await together;
    assert.equal(first, second);
    assert.equal(first.data.count, 0);
    assert.equal(first.data.available, false);
    const changes = [];
    widget.data.subscribe(name, result => changes.push(result.data));
    const interrupted = assert.rejects(widget.data.read(name), /inactive/);
    await settle();
    f.api.event("a", "suspend");
    await interrupted;
    f.api.event("a", "resume");
    await settle();
    assert.equal(pending.length, 2);
    pending.shift()(ready({count: 42}));
    pending.shift()(unavailable);
    await settle();
    assert.deepEqual(changes, [null]);
    await f.advance(60000);
    assert.equal(pending.length, 1);
    f.api.render([]);
    pending.shift()(ready({count: 43}));
    await settle();
    assert.deepEqual(changes, [null]);
    assert.deepEqual(requests(f), Array(4).fill(expected));
    f.api.dispose();
    assert.equal(f.tasks.size, 0);
});

test("the bounded scheduler fits two built-ins and three feeds of each kind", async () => {
    const f = fixture([plan()], ({request}) => request ? unavailable : ok(null));
    const {widget, load} = f.child();
    load();
    await f.advance(16);
    const names = ["workspace.summary", "git.changes", "public.a", "public.b", "public.c",
        "private.a", "private.b-2", "private." + "x".repeat(32)];
    const stop = names.map(source => widget.data.subscribe(source, () => {}));
    assert.throws(() => widget.data.subscribe("private.extra", () => {}), /Too many/);
    await settle();
    assert.deepEqual(requests(f).map(r => JSON.parse(r.args_json).name), names);
    stop.forEach(unsubscribe => unsubscribe());
    await f.advance(60000);
    assert.equal(requests(f).length, 8);
    f.api.dispose();
    assert.equal(f.tasks.size, 0);
});

test("a private timeout never replays a read or writes the result to storage", async () => {
    let finish;
    const f = fixture([plan()], ({request}) => {
        if (!request) return ok(null);
        if (request.method === "storage.read") return ok({revision: 1, value: {zoom: 2}});
        return new Promise(done => finish = done);
    });
    const {widget, load} = f.child();
    load();
    await f.advance(16);
    const denied = assert.rejects(widget.data.read(name), /Host request timed out/);
    await f.advance(25000);
    await denied;
    finish(ready({count: Number.MAX_SAFE_INTEGER}));
    await f.advance(120000);
    assert.deepEqual(requests(f), [expected]);
    const doc = await widget.storage.read();
    assert.equal(doc.revision, 1);
    assert.deepEqual(Object.keys(doc.value), ["zoom"]);
    assert.equal(doc.value.zoom, 2);
    f.api.dispose();
    assert.equal(f.tasks.size, 0);
});
