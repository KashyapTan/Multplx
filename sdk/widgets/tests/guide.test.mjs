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

function counter({preview = false, surface = "widget", saved = {revision: 0, value: null}, respond = () => {}} = {}) {
    let click;
    const button = {disabled: true, addEventListener: (event, fn) => {
        assert.equal(event, "click");
        click = fn;
    }};
    const status = {};
    const writes = [];
    const item = plan("counter", preview);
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

test("signed counter example stays read-only until ready and restores its saved count", async () => {
    assert.ok(Buffer.byteLength(guide) <= 8192);
    assert.ok(Buffer.byteLength(JSON.stringify(stage)) <= 32768);
    assert.deepEqual(manifest.permissions, []);
    const edit = examples.find(s => s.edits).edits[0];
    assert.equal(html.split(edit.old).length, 2);
    const f = counter();
    await settle();
    assert.equal(f.button.disabled, true);
    assert.equal(f.click(), undefined);
    await f.advance(16);
    assert.equal(f.button.disabled, false);
    const first = f.click();
    await f.click(); // ignore rapid re-entry while a save is outstanding
    await first;
    await f.click();
    assert.deepEqual(f.writes, [{expected_revision: 0, value: 1}, {expected_revision: 1, value: 2}]);
    assert.match(f.button.textContent, /2$/);
    f.api.dispose();

    const preview = counter({preview: true, saved: f.saved});
    await preview.advance(166);
    assert.match(preview.button.textContent, /2$/);
    assert.equal(preview.button.disabled, true);
    assert.equal(preview.click(), undefined);
    assert.deepEqual(preview.writes, []);
    preview.api.dispose();
});

test("the signed example uses a single saved document across every advertised surface", async () => {
    const surfaces = ["widget", "expanded", "sidebar", "chat", "composer", "inspector", "workspace", "window"];
    assert.deepEqual([...manifest.surfaces].sort(), [...surfaces].sort());
    const saved = {revision: 0, value: null};
    for (const [count, surface] of surfaces.entries()) {
        const f = counter({saved, surface});
        await f.advance(16);
        assert.equal(f.button.textContent, "Add one · " + count);
        await f.click();
        assert.deepEqual(f.writes, [{expected_revision: count, value: count + 1}]);
        f.api.dispose();
        assert.equal(f.tasks.size, 0);
    }
    assert.deepEqual(saved, {revision: 8, value: 8});
});

test("signed counter rereads concurrent edits and rejects incompatible saved data", async () => {
    const f = counter();
    await f.advance(16);
    Object.assign(f.saved, {revision: 5, value: 20});
    await f.click();
    assert.deepEqual(f.saved, {revision: 5, value: 20});
    assert.match(f.button.textContent, /20$/);
    assert.match(f.status.textContent, /Check/);
    await f.click();
    assert.deepEqual(f.saved, {revision: 6, value: 21});
    f.api.dispose();

    const incompatible = counter({preview: true, saved: {revision: 9, value: "unknown"}});
    await incompatible.advance(166);
    assert.equal(incompatible.messages.at(-1).type, "error");
    assert.deepEqual(incompatible.writes, []);
    incompatible.api.dispose();
});

test("signed counters reflect sibling saves without losing a change during a read", async () => {
    const saved = {revision: 0, value: null};
    let reads = 0, resolve;
    const first = counter({saved}), second = counter({saved, respond(request) {
        if (request.method === "storage.read" && ++reads === 2)
            return new Promise(done => resolve = done);
    }});
    await first.advance(16);
    await settle(); // Second has read revision 0 but is still initializing.
    await first.click();
    second.api.storageChanged("counter", saved.revision);
    await second.advance(16);
    const older = {...saved};
    assert.equal(second.button.disabled, true);
    await second.click();
    for (let i = 0; i < 2; i++) {
        await first.click();
        second.api.storageChanged("counter", saved.revision);
        await settle();
    }
    assert.equal(reads, 2);
    resolve({ok: true, value: older});
    await settle();
    assert.equal(reads, 3);
    assert.deepEqual(second.writes, []);
    assert.match(second.button.textContent, /3$/);
    assert.equal(second.button.disabled, false);
    await second.click();
    assert.deepEqual(second.writes, [{expected_revision: 3, value: 4}]);
    first.api.storageChanged("counter", saved.revision);
    await settle();
    assert.match(first.button.textContent, /4$/);
    first.api.dispose();
    second.api.dispose();
});

test("signed counter locks on invalid sibling data and recovers without writing", async () => {
    const f = counter({saved: {revision: 1, value: 8}});
    await f.advance(16);
    Object.assign(f.saved, {revision: 2, value: "not a counter"});
    f.api.storageChanged("counter", 2);
    await settle();
    assert.equal(f.button.disabled, true);
    assert.match(f.button.textContent, /8$/);
    assert.match(f.status.textContent, /Reopen/);
    await f.click();
    Object.assign(f.saved, {revision: 3, value: 9});
    f.api.storageChanged("counter", 3);
    await settle();
    assert.match(f.button.textContent, /9$/);
    assert.equal(f.button.disabled, false);
    assert.deepEqual(f.writes, []);
    f.api.dispose();
});

test("a sibling save during an outstanding counter write never replays the attempted increment", async () => {
    const saved = {revision: 1, value: 2};
    let rejectSave;
    const f = counter({saved, respond(request) {
        if (request.method === "storage.write")
            return new Promise(done => rejectSave = done);
    }});
    await f.advance(16);
    const attempted = f.click();
    await settle();
    Object.assign(saved, {revision: 2, value: 8});
    f.api.storageChanged("counter", 2);
    await settle();
    assert.equal(f.button.disabled, true);
    rejectSave({ok: false, error: "Stale revision", code: "storage_conflict"});
    await attempted;
    assert.match(f.button.textContent, /8$/);
    assert.match(f.status.textContent, /Check/);
    assert.equal(f.button.disabled, false);
    assert.deepEqual(f.messages.filter(m => m.request).map(m => m.request.method),
        ["storage.read", "storage.write", "storage.read"]);
    f.api.dispose();
});
