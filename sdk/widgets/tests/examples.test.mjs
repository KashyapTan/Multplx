import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { fixture, plan, settle } from "./harness.mjs";

function example(name) {
    const artifact = JSON.parse(readFileSync(new URL("../dist/" + name + ".json", import.meta.url)));
    assert.equal(artifact.manifest.sdkVersion, 1);
    assert.match(JSON.parse(artifact.source)["main.ts"], /multplx\.initialize/);
    assert.doesNotMatch(artifact.html, /\b(fetch|setInterval|setTimeout|XMLHttpRequest|WebSocket)\b|https?:\/\//);
    assert.ok(Buffer.byteLength(artifact.html) < 10000);
    return artifact.html.split("<script>")[1].split("</script>")[0];
}

class Element {
    children = [];
    events = new Map();
    dataset = {};
    clientWidth = 300;
    clientHeight = 200;
    append(...items) { this.children.push(...items); }
    remove() { this.removed = true; }
    addEventListener(name, fn, {signal}) {
        this.events.set(name, fn);
        signal.addEventListener("abort", () => this.events.delete(name));
    }
    dispatch(name, event) { this.events.get(name)(event); }
    getBoundingClientRect() { return {left: 0, top: 0, width: this.clientWidth, height: this.clientHeight}; }
    setPointerCapture() {}
}

function sketch(saved = {revision: 0, value: null}, preview = false, respond = () => {}) {
    const writes = [];
    const f = fixture([plan("sketch", preview)], ({request}) => {
        if (!request) return {ok: true, value: null};
        const override = respond(request);
        if (override) return override;
        if (request.method === "storage.write") {
            const {expected_revision, value} = JSON.parse(request.args_json);
            if (expected_revision !== saved.revision) return {ok: false, error: "Conflict"};
            Object.assign(saved, {revision: saved.revision + 1, value});
            writes.push({...saved});
        }
        return {ok: true, value: saved};
    });
    const elements = new Map(["canvas", "#status", "#save", "#undo", "#redo"].map(key => [key, new Element()]));
    const canvas = elements.get("canvas");
    const segments = [], widths = [];
    let observer;
    canvas.getContext = () => new Proxy({
        clearRect: () => segments.length = widths.length = 0,
        lineTo: (...args) => segments.push(args),
        stroke() { widths.push(this.lineWidth); }
    }, {
        get: (object, name) => object[name] ?? (() => {})
    });
    const child = f.child(0, {querySelector: key => elements.get(key), querySelectorAll: () => []}, {
        devicePixelRatio: 2, AbortController,
        getComputedStyle: () => ({getPropertyValue: () => "#444"}),
        ResizeObserver: class {
            constructor(fn) { observer = this; this.fn = fn; }
            observe() { this.observing = true; }
            disconnect() { this.observing = false; }
        }
    });
    child.run(example("whiteboard"));
    child.load();
    return {...f, canvas, elements, segments, widths, writes, observer: () => observer,
        key: key => child.window.dispatch("keydown", {key, target: canvas, preventDefault() {}})};
}

test("whiteboard packages editable source and persists pointer and keyboard strokes across resize and reload", async () => {
    const f = sketch();
    await f.advance(16);
    const {canvas} = f;
    assert.equal(canvas.width, 600);
    canvas.dispatch("pointerdown", {button: 0, pointerId: 1, clientX: 60, clientY: 20});
    canvas.dispatch("pointerup", {pointerId: 1, clientX: 300, clientY: 160});
    f.key(" ");
    f.key("ArrowRight");
    f.key(" ");
    await f.advance(16);
    assert.equal(f.writes.length, 2);
    assert.equal(f.writes[1].value.strokes.length, 2);
    f.elements.get("#undo").dispatch("click");
    await settle();
    assert.equal(f.writes[2].value.strokes.length, 1);
    f.elements.get("#redo").dispatch("click");
    await settle();
    assert.equal(f.writes[3].value.strokes.length, 2);
    canvas.clientWidth = 600;
    f.observer().fn();
    await f.advance(16);
    assert.equal(canvas.width, 1200);
    // The 320 × 200 sheet is centered in 600 × 200. Its right edge stays at x = 460.
    assert.ok(f.segments.some(([x, y]) => x === 460 && y === 164));
    f.api.dispose();
    assert.equal(canvas.events.size, 0);
    assert.equal(f.observer().observing, false);
    assert.equal(f.tasks.size, 0);
    const reload = sketch(f.writes.at(-1), true);
    await reload.advance(166);
    assert.equal(reload.writes.length, 0);
    assert.ok(reload.segments.some(([x, y]) => x === 300 && y === 160));
    assert.equal(reload.messages.at(-1).type, "heartbeat");
    reload.api.dispose();
});

test("incompatible saved sketches fail preview and write conflicts keep a visible unsaved state", async () => {
    const preview = sketch({revision: 2, value: {format: 2}}, true);
    await preview.advance(166);
    assert.deepEqual(preview.messages.map(message => message.type), ["request", "error"]);
    const edit = sketch(undefined, false, request => request.method === "storage.write" && {ok: false});
    await edit.advance(16);
    edit.key(" ");
    edit.key(" ");
    await settle();
    assert.match(edit.elements.get("#status").textContent, /Unsaved/);
    assert.equal(edit.elements.get("#save").hidden, false);
    assert.equal(edit.writes.length, 0);
    edit.api.dispose();
});

function readings(snapshots, preview = false) {
    const {manifest} = JSON.parse(readFileSync(new URL("../dist/readings.json", import.meta.url)));
    assert.deepEqual(manifest.permissions, ["public.readings"]);
    assert.deepEqual(manifest.sources, [{name: "public.readings", url: "https://data.example.org/readings.json"}]);
    const f = fixture([plan("a", preview)], ({request}) => {
        if (!request) return {ok: true, value: null};
        assert.deepEqual(JSON.parse(request.args_json), {name: "public.readings"});
        const next = snapshots.shift();
        if (next instanceof Error) return {ok: false, error: next.message};
        return {ok: true, value: {retry_after_ms: 500, ...next}};
    });
    const board = new Element(), stamp = new Element(), count = new Element();
    const child = f.child(0, {createElement: () => new Element(),
        querySelector: key => ({"#stamp": stamp, "#count": count, main: board})[key]});
    child.run(example("readings"));
    child.load();
    return {...f, board, stamp, count};
}

test("readings reuse cards and distinguish the source date, stale readings and unavailable data", async () => {
    // Midnight in UTC has already crossed into a different calendar year from the source.
    const asOf = Date.UTC(2027, 0, 1, 3, 30);
    const item = value => ({label: "North wing", value, unit: "visitors"});
    const f = readings([
        {version: 1, asOf, stale: false, data: {date: "2026-12-31", readings: [item(96)]}},
        {version: 2, asOf, stale: false, data: {date: "2026-12-31", readings: [item(97)]}},
        {version: 2, asOf, stale: true, error: "Offline", data: {date: "2026-12-31", readings: [item(97)]}},
        {version: 0, asOf: null, stale: true, data: null, error: "Request unavailable"}
    ]);
    const {board, stamp} = f;
    await f.advance(16);
    const card = board.children[0];
    const field = card.children[1];
    assert.equal(field.textContent, "96");
    assert.equal(f.count.textContent, "1 item");
    assert.equal(stamp.textContent, "Readings · 2026-12-31");
    await f.advance(500);
    assert.equal(field.textContent, "97");
    assert.equal(board.children.length, 1);
    await f.advance(500);
    assert.equal(stamp.textContent, "Cached · Readings · 2026-12-31");
    assert.equal(board.dataset.stale, "true");
    await f.advance(500);
    assert.equal(card.removed, true);
    assert.equal(stamp.textContent, "No data");
    assert.equal(f.count.textContent, "");
    f.api.dispose();
    assert.equal(f.tasks.size, 0);
});

test("readings recover in the same widget after the host denies a request", async () => {
    const f = readings([
        new Error("Internal details"),
        {retry_after_ms: 500},
        {version: 1, stale: false, data: {date: "2026-12-29", readings: []}},
        {version: 2, stale: false, data: {date: "2026-12-29", readings: [
            {label: "Quiet room", value: 0, unit: "visitors"}
        ]}}
    ]);
    await f.advance(16);
    assert.equal(f.stamp.textContent, "No data");
    assert.equal(f.board.children.length, 0);
    await f.advance(30000);
    assert.equal(f.stamp.textContent, "No data");
    await f.advance(500);
    assert.equal(f.stamp.textContent, "No readings · 2026-12-29");
    await f.advance(500);
    assert.equal(f.count.textContent, "1 item");
    assert.equal(f.board.children.length, 1);
    assert.equal(f.board.children[0].children[1].textContent, "0");
    assert.equal(f.messages.some(m => m.type === "error"), false);
    assert.equal(f.messages.filter(m => m.type === "ready").length, 1);
    f.api.dispose();
    assert.equal(f.tasks.size, 0);
});

test("empty lists retain their source date and stale state, invalid dates stay unknown", async () => {
    const empty = (date, version, stale = false) => ({version, stale, asOf: Date.UTC(2028, 2, 1),
        data: {date, readings: []}, ...(stale ? {error: "Offline"} : {})});
    const f = readings([empty("2028-02-29", 1), empty("2028-02-29", 1, true),
        empty("2027-02-29", 2), empty("2028-13-20", 3, true), empty("bad date", 4)]);
    await f.advance(16);
    assert.equal(f.stamp.textContent, "No readings · 2028-02-29");
    await f.advance(500);
    assert.equal(f.stamp.textContent, "Cached · No readings · 2028-02-29");
    await f.advance(500);
    assert.equal(f.stamp.textContent, "No readings · Date unavailable");
    await f.advance(500);
    assert.equal(f.stamp.textContent, "Cached · No readings · Date unavailable");
    await f.advance(500);
    assert.equal(f.stamp.textContent, "No readings · Date unavailable");
    f.api.dispose();
});

function mark(view, x) {
    view.canvas.dispatch("pointerdown", {button: 0, pointerId: 1, clientX: x, clientY: 20});
    view.canvas.dispatch("pointerup", {pointerId: 1, clientX: x, clientY: 80});
}

test("clean boards follow sibling saves and coalesce changes without echoing edits", async () => {
    const shared = {revision: 0, value: null};
    let reads = 0, resolve;
    const first = sketch(shared);
    const second = sketch(shared, false, request => {
        if (request.method === "storage.read" && ++reads === 2)
            return new Promise(done => resolve = done);
    });
    await first.advance(16);
    await second.advance(16);
    mark(first, 30);
    await settle();
    second.api.storageChanged("sketch", shared.revision);
    await settle();
    const older = {...shared};
    for (const x of [90, 150]) {
        mark(first, x);
        await settle();
        second.api.storageChanged("sketch", shared.revision);
        await settle();
    }
    assert.equal(reads, 2);
    resolve({ok: true, value: older});
    await second.advance(16);
    assert.equal(reads, 3);
    assert.deepEqual(second.segments.map(([x]) => x), [30, 30, 90, 90, 150, 150]);
    assert.equal(second.writes.length, 0);
    mark(second, 210);
    await settle();
    assert.equal(shared.revision, 4);
    first.api.storageChanged("sketch", shared.revision);
    await first.advance(16);
    assert.deepEqual(first.segments.map(([x]) => x), [30, 30, 90, 90, 150, 150, 210, 210]);
    assert.equal(first.writes.length, 3);
    first.api.dispose();
    second.api.dispose();
});

test("strokes in progress and edits during sibling reads require deliberate discard", async () => {
    for (const when of ["before", "during"]) {
        const shared = {revision: 0, value: null};
        let reads = 0, resolve;
        const view = sketch(shared, false, request => {
            if (request.method === "storage.read" && ++reads === 2 && when === "during")
                return new Promise(done => resolve = done);
        });
        await view.advance(16);
        const peer = {format: 1, strokes: [{pen: 1, points: [[1000, 5000], [1000, 6000]]}]};
        Object.assign(shared, {revision: 1, value: peer});
        if (when === "before") view.key(" ");
        view.api.storageChanged("sketch", shared.revision);
        await settle();
        if (when === "before") {
            assert.equal(reads, 1);
            view.key("ArrowRight");
            view.key(" ");
        } else {
            mark(view, 150);
            resolve({ok: true, value: shared});
        }
        await view.advance(16);
        const action = view.elements.get("#save");
        assert.equal(action.textContent, "Discard mine and reload");
        assert.match(view.elements.get("#status").textContent, /Unsaved/);
        assert.equal(view.segments[0][0], 150);
        assert.equal(view.messages.some(m => m.request?.method === "storage.write"), false);
        action.dispatch("click");
        await view.advance(16);
        assert.deepEqual(view.segments.map(([x]) => x), [30, 30]);
        assert.equal(action.hidden, true);
        assert.equal(shared.revision, 1);
        view.api.dispose();
    }
});

test("a suspended or incompatible refresh keeps the last valid board until a successful read", async () => {
    const shared = {revision: 0, value: null};
    let reads = 0, resolve;
    const view = sketch(shared, false, request => {
        if (request.method === "storage.read" && ++reads === 2)
            return new Promise(done => resolve = done);
    });
    await view.advance(16);
    mark(view, 120);
    await view.advance(16);
    view.api.storageChanged("sketch", 2);
    await settle();
    view.api.event("sketch", "suspend");
    await settle();
    resolve({ok: true, value: {revision: 2, value: null}});
    Object.assign(shared, {revision: 3, value: {format: 2}});
    view.api.storageChanged("sketch", 3);
    view.api.event("sketch", "resume");
    await view.advance(16);
    assert.deepEqual(view.segments.map(([x]) => x), [120, 120]);
    const retry = view.elements.get("#save");
    assert.equal(retry.textContent, "Reload board");
    Object.assign(shared, {revision: 4, value: null});
    retry.dispatch("click");
    await view.advance(16);
    assert.deepEqual(view.segments, []);
    assert.equal(retry.hidden, true);
    assert.equal(view.writes.length, 1);
    view.api.dispose();
});

test("two live boards preserve local marks until explicit discard and resume at the latest revision", async () => {
    const shared = {revision: 0, value: null};
    const first = sketch(shared), second = sketch(shared);
    await first.advance(16);
    await second.advance(16);
    const action = second.elements.get("#save");
    const status = second.elements.get("#status");
    const requests = () => second.messages.filter(m => m.request).map(m => m.request.method);
    mark(first, 30);
    await settle();
    mark(second, 90);
    await second.advance(16);
    assert.match(status.textContent, /Unsaved/);
    mark(second, 120);
    await second.advance(10000);
    assert.deepEqual(requests(), ["storage.read", "storage.write"]);
    assert.equal(shared.revision, 1);
    action.dispatch("click");
    await settle();
    assert.match(action.textContent, /Discard/);
    action.dispatch("click", {detail: 2});
    await settle();
    assert.deepEqual(requests(), ["storage.read", "storage.write", "storage.read"]);
    assert.deepEqual(second.segments.map(([x]) => x), [90, 90, 120, 120]);

    mark(first, 150);
    await settle();
    action.dispatch("click");
    await second.advance(16);
    assert.equal(shared.revision, 2);
    assert.deepEqual(second.segments.map(([x]) => x), [30, 30, 150, 150]);
    assert.equal(action.hidden, true);
    assert.equal(second.elements.get("#redo").disabled, true);
    mark(second, 210);
    await second.advance(16);
    assert.equal(shared.revision, 3);
    assert.deepEqual(shared.value.strokes.map(line => line.points[0][0]), [1000, 5000, 7000]);
    assert.equal(status.textContent, "Saved");
    first.api.dispose();
    second.api.dispose();
});

test("recovery retries a transient failure only on an unchanged revision", async () => {
    let failed = false;
    const view = sketch(undefined, false, request => {
        if (request.method === "storage.write" && !failed) {
            failed = true;
            return {ok: false, error: "Busy"};
        }
    });
    await view.advance(16);
    mark(view, 60);
    await view.advance(16);
    const retry = view.elements.get("#save");
    assert.equal(retry.textContent, "Check and retry");
    retry.dispatch("click");
    await settle();
    assert.deepEqual(view.messages.filter(m => m.request).map(m => m.request.method),
        ["storage.read", "storage.write", "storage.read", "storage.write"]);
    assert.equal(view.writes.length, 1);
    assert.equal(view.writes[0].revision, 1);
    assert.equal(retry.hidden, true);
    view.api.dispose();
});

test("edits started during reload stay local and incompatible snapshots never replace them", async () => {
    const shared = {revision: 0, value: null};
    let readCount = 0, resolve;
    const view = sketch(shared, false, request => {
        if (request.method !== "storage.read") return;
        if (++readCount === 3) return new Promise(done => resolve = done);
    });
    await view.advance(16);
    Object.assign(shared, {revision: 1, value: {format: 1, strokes: []}});
    mark(view, 30);
    await settle();
    const action = view.elements.get("#save");
    action.dispatch("click");
    await settle();
    action.dispatch("click");
    await settle();
    assert.equal(action.disabled, true);
    mark(view, 60);
    resolve({ok: true, value: shared});
    await view.advance(16);
    assert.equal(action.disabled, false);
    assert.deepEqual(view.segments.map(([x]) => x), [30, 30, 60, 60]);
    Object.assign(shared, {revision: 2, value: {format: 2}});
    action.dispatch("click");
    await view.advance(16);
    assert.deepEqual(view.segments.map(([x]) => x), [30, 30, 60, 60]);
    assert.match(view.elements.get("#status").textContent, /Unsaved/);
    assert.equal(view.writes.length, 0);
    view.api.dispose();
});

test("whiteboard circles retain their radius on both axes after expansion and v1 reload", async () => {
    const view = sketch();
    const {canvas} = view;
    canvas.clientHeight = 167;
    await view.advance(16);
    mark(view, 3); // Outside the centered sheet.
    await settle();
    assert.equal(view.writes.length, 0);
    const samples = 32;
    for (let i = 0; i <= samples; ++i) {
        const theta = i * 2 * Math.PI / samples;
        const event = {button: 0, pointerId: 9, clientX: 150 + 50 * Math.cos(theta),
            clientY: 83.5 + 50 * Math.sin(theta)};
        canvas.dispatch(i === 0 ? "pointerdown" : i === samples ? "pointerup" : "pointermove", event);
    }
    await view.advance(16);
    function checkCircle(frame, width, height, radius) {
        assert.equal(frame.canvas.width, width * 2);
        assert.equal(frame.canvas.height, height * 2);
        assert.deepEqual(frame.widths, [2.5]);
        assert.equal(frame.segments.length, samples + 1);
        for (const [x, y] of frame.segments) {
            assert.ok(Math.abs(Math.hypot(x - width / 2, y - height / 2) - radius) < 0.05);
        }
    }
    checkCircle(view, 300, 167, 50);
    canvas.clientWidth = 700;
    canvas.clientHeight = 357;
    view.observer().fn();
    await view.advance(16);
    checkCircle(view, 700, 357, 50 * 357 / 167);
    assert.equal(view.writes.length, 1);
    assert.equal(view.writes[0].value.format, 1);
    const restored = sketch(view.writes[0], true);
    restored.canvas.clientWidth = 320;
    restored.canvas.clientHeight = 400;
    await restored.advance(166);
    checkCircle(restored, 320, 400, 50 * 200 / 167);
    assert.equal(restored.writes.length, 0);
    restored.api.dispose();
    view.api.dispose();
});

test("legacy coordinates keep their positions and keyboard movement uses equal distances", async () => {
    const original = {pen: 0, points: [[0, 0], [10000, 10000]]};
    const view = sketch({revision: 7, value: {format: 1, strokes: [original]}});
    view.canvas.clientWidth = 600;
    await view.advance(16);
    assert.deepEqual(view.segments, [[140, 0], [460, 200]]);
    assert.equal(view.writes.length, 0);
    for (const key of [" ", "ArrowRight", "ArrowDown", " "]) view.key(key);
    await view.advance(16);
    const [start, right, down] = view.segments.slice(-3);
    assert.deepEqual(start, [300, 100]);
    assert.ok(right[0] > start[0]);
    assert.ok(Math.abs(right[0] - start[0] - (down[1] - right[1])) < 0.001);
    assert.equal(view.writes[0].revision, 8);
    assert.deepEqual(view.writes[0].value.strokes[0], original);
    view.api.dispose();
});

test("readings retain long labels and exact text beyond two rows", async () => {
    const labels = ["Main", "South", "North", "East", "Long <label> with literal markup"];
    const data = {date: "2023-12-31", readings: labels.map((label, i) => ({label, value: i + 0.25, unit: "units"}))};
    const f = readings([{version: 1, asOf: 1704067200000, stale: false, data}]);
    await f.advance(16);
    assert.equal(f.count.textContent, "5 items");
    assert.equal(f.board.children.length, 5);
    const [label, value, unit] = f.board.children[4].children;
    assert.equal(label.textContent, labels[4]);
    assert.equal(value.textContent, "4.25");
    assert.equal(unit.textContent, "units");
    f.api.dispose();
});

test("the public feed validates external data and stays offline in preview", async () => {
    const preview = readings([], true);
    await preview.advance(166);
    assert.deepEqual(preview.messages.map(m => m.type), ["ready", "heartbeat"]);
    preview.api.dispose();
    const valid = {label: "Meter", value: 1, unit: "units"};
    const malformed = [false, {}, [], {readings: [null]}, {readings: [valid, {value: "1"}]},
        {readings: [{...valid, label: " "}]}, {readings: Array(65).fill(valid)}];
    const f = readings(malformed.map((data, i) => ({version: i + 1, stale: false, data})));
    for (let i = 0; i < malformed.length; i++) {
        await f.advance(i ? 500 : 16);
        assert.equal(f.stamp.textContent, "No data");
        assert.equal(f.board.children.length, 0);
    }
    assert.equal(f.messages.some(m => m.type === "error"), false);
    f.api.dispose();
});
