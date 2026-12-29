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

function counter({preview = false, saved = {revision: 0, value: null}} = {}) {
    let click;
    const button = {disabled: true, addEventListener: (event, fn) => {
        assert.equal(event, "click");
        click = fn;
    }};
    const status = {};
    const writes = [];
    const f = fixture([plan("counter", preview)], ({request}) => {
        if (!request) return {ok: true, value: null};
        if (request.method === "storage.read") return {ok: true, value: saved};
        assert.equal(request.method, "storage.write");
        const {expected_revision, value} = JSON.parse(request.args_json);
        writes.push({expected_revision, value});
        if (expected_revision !== saved.revision) return {ok: false, error: "Stale revision"};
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
    assert.deepEqual(manifest.permissions, ["storage"]);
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
