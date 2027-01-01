import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { fixture, plan, settle } from "./harness.mjs";

// Exercise the exact request shipped in the signed authoring instructions.
const guide = readFileSync(new URL("../../../macos/Runtime/.agents/skills/multplx-extension/SKILL.md", import.meta.url), "utf8");
const examples = guide.split("`").filter(s => s.startsWith('{"')).map(s => JSON.parse(s));
const stage = examples.find(s => s.operation === "widget_stage");
const {html, manifest} = stage.arguments;
const script = html.split("<script>")[1].split("</script>")[0];

function mountGuide({preview = false, surface = "widget", saved = {revision: 0, value: null}, respond = () => {}} = {}) {
    let click;
    const button = {disabled: true, addEventListener: (event, fn) => {
        assert.equal(event, "click");
        click = fn;
    }};
    const status = {};
    const writes = [];
    const item = plan(manifest.id, preview);
    item.context.surface = surface;
    const f = fixture([item], ({request}) => {
        if (!request) return {ok: true, value: null};
        const override = respond(request);
        if (override) return override;
        if (request.method === "storage.read") return {ok: true, value: saved};
        assert.equal(request.method, "storage.write");
        const {expected_revision, value} = JSON.parse(request.args_json);
        writes.push({expected_revision, value});
        if (expected_revision !== saved.revision)
            return {ok: false, error: "Stale revision", code: "storage_conflict"};
        Object.assign(saved, {revision: saved.revision + 1, value});
        return {ok: true, value: saved};
    });
    const child = f.child(0, {querySelector: tag => ({button, small: status})[tag]});
    child.run(script);
    child.load();
    return {...f, button, status, writes, saved, click: () => click?.()};
}

test("the signed Home instructions point to the side controls in the title menu", () => {
    assert.ok(manifest.surfaces.includes("widget"));
    assert.equal(manifest.side, undefined);
    assert.match(guide, /Home[^\n]*Move to left[^\n]*right/i);
    assert.doesNotMatch(guide, /No left rail widgets/i);
});

test("signed SDK skeleton stays read-only until ready and restores saved state", async () => {
    assert.ok(Buffer.byteLength(guide) <= 8192);
    assert.ok(Buffer.byteLength(JSON.stringify(stage)) <= 32768);
    assert.deepEqual(manifest.permissions, []);
    assert.equal(stage.action, "invoke");
    assert.equal(stage.arguments.expected_revision, 0);
    assert.equal(manifest.sdkVersion, 1);
    assert.equal(manifest.sources, undefined);
    assert.doesNotMatch(guide, /https?:\/\//i);
    const update = examples.find(s => s.edits);
    assert.equal(update.id, manifest.id);
    const edit = update.edits[0];
    assert.equal(html.split(edit.old).length, 2);
    const f = mountGuide();
    await settle();
    assert.equal(f.button.disabled, true);
    assert.equal(f.click(), undefined);
    await f.advance(16);
    assert.equal(f.button.disabled, false);
    const first = f.click();
    await f.click(); // ignore rapid re-entry while a save is outstanding
    await first;
    const snapshot = {...f.saved};
    await f.click();
    assert.deepEqual(f.writes, [{expected_revision: 0, value: true}, {expected_revision: 1, value: false}]);
    assert.match(f.button.textContent, /^Off$/);
    f.api.dispose();

    const preview = mountGuide({preview: true, saved: snapshot});
    await preview.advance(166);
    assert.equal(preview.button.textContent, "On");
    assert.equal(preview.button.disabled, true);
    assert.equal(preview.click(), undefined);
    assert.deepEqual(preview.writes, []);
    preview.api.dispose();
});

test("the signed example uses a single saved document across every advertised surface", async () => {
    const surfaces = ["widget", "expanded", "sidebar", "chat", "composer", "inspector", "workspace", "window"];
    assert.deepEqual([...manifest.surfaces].sort(), [...surfaces].sort());
    const saved = {revision: 0, value: null};
    for (const [revision, surface] of surfaces.entries()) {
        const f = mountGuide({saved, surface});
        await f.advance(16);
        assert.equal(f.button.textContent, revision % 2 ? "On" : "Off");
        await f.click();
        assert.deepEqual(f.writes, [{expected_revision: revision, value: revision % 2 === 0}]);
        f.api.dispose();
        assert.equal(f.tasks.size, 0);
    }
    assert.deepEqual(saved, {revision: surfaces.length, value: false});
});

test("signed SDK skeleton rereads concurrent edits and rejects incompatible saved data", async () => {
    const f = mountGuide();
    await f.advance(16);
    Object.assign(f.saved, {revision: 5, value: true});
    await f.click();
    assert.deepEqual(f.saved, {revision: 5, value: true});
    assert.match(f.button.textContent, /^On$/);
    assert.match(f.status.textContent, /Check/);
    await f.click();
    assert.deepEqual(f.saved, {revision: 6, value: false});
    f.api.dispose();

    const incompatible = mountGuide({preview: true, saved: {revision: 9, value: "unknown"}});
    await incompatible.advance(166);
    assert.equal(incompatible.messages.at(-1).type, "error");
    assert.deepEqual(incompatible.writes, []);
    incompatible.api.dispose();
});

test("signed SDK views reflect sibling saves without losing a change during a read", async () => {
    const saved = {revision: 0, value: null};
    let reads = 0, resolve;
    const first = mountGuide({saved}), second = mountGuide({saved, respond(request) {
        if (request.method === "storage.read" && ++reads === 2)
            return new Promise(done => resolve = done);
    }});
    await first.advance(16);
    await settle(); // Second has read revision 0 but is still initializing.
    await first.click();
    second.api.storageChanged(manifest.id, saved.revision);
    await second.advance(16);
    const older = {...saved};
    assert.equal(second.button.disabled, true);
    await second.click();
    for (let i = 0; i < 3; i++) {
        await first.click();
        second.api.storageChanged(manifest.id, saved.revision);
        await settle();
    }
    assert.equal(reads, 2);
    resolve({ok: true, value: older});
    await settle();
    assert.equal(reads, 3);
    assert.deepEqual(second.writes, []);
    assert.equal(second.button.textContent, "Off");
    assert.equal(second.button.disabled, false);
    await second.click();
    assert.deepEqual(second.writes, [{expected_revision: 4, value: true}]);
    first.api.storageChanged(manifest.id, saved.revision);
    await settle();
    assert.equal(first.button.textContent, "On");
    first.api.dispose();
    second.api.dispose();
});

test("signed SDK skeleton locks on invalid sibling data and recovers without writing", async () => {
    const f = mountGuide({saved: {revision: 1, value: true}});
    await f.advance(16);
    Object.assign(f.saved, {revision: 2, value: "bad state"});
    f.api.storageChanged(manifest.id, 2);
    await settle();
    assert.equal(f.button.disabled, true);
    assert.match(f.button.textContent, /^On$/);
    assert.match(f.status.textContent, /Reopen/);
    await f.click();
    Object.assign(f.saved, {revision: 3, value: false});
    f.api.storageChanged(manifest.id, 3);
    await settle();
    assert.match(f.button.textContent, /^Off$/);
    assert.equal(f.button.disabled, false);
    assert.deepEqual(f.writes, []);
    f.api.dispose();
});

test("a sibling save during an outstanding write never replays the attempted change", async () => {
    const saved = {revision: 1, value: false};
    let rejectSave;
    const f = mountGuide({saved, respond(request) {
        if (request.method === "storage.write")
            return new Promise(done => rejectSave = done);
    }});
    await f.advance(16);
    const attempted = f.click();
    await settle();
    Object.assign(saved, {revision: 2, value: true});
    f.api.storageChanged(manifest.id, 2);
    await settle();
    assert.equal(f.button.disabled, true);
    rejectSave({ok: false, error: "Stale revision", code: "storage_conflict"});
    await attempted;
    assert.match(f.button.textContent, /^On$/);
    assert.match(f.status.textContent, /Check/);
    assert.equal(f.button.disabled, false);
    assert.deepEqual(f.messages.filter(m => m.request).map(m => m.request.method),
        ["storage.read", "storage.write", "storage.read"]);
    f.api.dispose();
});

test("the signed public feed example waits for live ready and preserves false", async () => {
    const example = guide.split("`").find(s => s.includes('multplx.http.get("public.feed")'));
    assert.ok(example, "show a working one-time public feed read");
    for (const preview of [false, true]) {
        const f = fixture([plan("feed", preview)], ({request}) => {
            if (!request) return {ok: true, value: null};
            assert.equal(request.method, "data.read");
            assert.equal(JSON.parse(request.args_json).name, "public.feed");
            return {ok: true, value: {data: {active: false}, version: 1, stale: false, retry_after_ms: 300000}};
        });
        const values = [];
        const child = f.child(0, {}, {update: snapshot => values.push(snapshot?.data?.active)});
        child.run(example);
        child.load();
        await settle();
        assert.equal(f.messages.length, 0);
        await f.advance(16);
        assert.deepEqual(f.messages.map(m => m.type), preview ? ["ready"] : ["ready", "request"]);
        assert.deepEqual(values, preview ? [] : [false]);
        f.api.dispose();
        assert.equal(f.tasks.size, 0);
    }
});

test("signed counter example distinguishes a quiet workspace from missing data", async () => {
    const expression = guide.split("`").find(s => s.startsWith("data?.active"));
    assert.ok(expression, "the guide needs an executable active count example");
    const snapshots = [
        null,
        {agents: 12, active: 0, projects: 3, pending: 0},
        {agents: 12, active: 1, projects: 3, pending: 0},
    ];
    let reads = 0;
    const f = fixture([plan()], ({request}) => {
        if (!request) return {ok: true, value: null};
        assert.equal(request.method, "data.read");
        assert.equal(JSON.parse(request.args_json).name, "workspace.summary");
        return {ok: true, value: {data: snapshots[reads++], version: reads, stale: false, retry_after_ms: 1000}};
    });
    const output = {};
    const child = f.child(0, {querySelector: () => output});
    child.run(`multplx.initialize(({preview}) => {
        if (preview) return;
        multplx.on("destroy", multplx.data.subscribe("workspace.summary", ({data}) => {
            document.querySelector("output").textContent = String(${expression});
        }));
    });`);
    child.load();
    await f.advance(16);
    assert.equal(output.textContent, "—");
    await f.advance(1000);
    assert.equal(output.textContent, "0");
    await f.advance(1000);
    assert.equal(output.textContent, "1");
    assert.equal(reads, 3);
    f.api.dispose();
    assert.equal(f.tasks.size, 0);
});
