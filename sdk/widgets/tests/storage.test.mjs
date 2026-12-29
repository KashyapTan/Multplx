import test from "node:test";
import assert from "node:assert/strict";
import { fixture, plan, settle } from "./harness.mjs";

const conflict = {ok: false, code: "storage_conflict", error: "Saved state changed"};

test("separate promise branches retain the same recoverable conflict", async () => {
    const f = fixture([plan()], ({request}) => request ? conflict : {ok: true, value: null});
    const a = f.child();
    a.load();
    await f.advance(16);
    const save = a.widget.storage.write(0, 1);
    const branches = await Promise.allSettled([save.then(() => {}), save.finally(() => {})]);
    assert.equal(branches[0].reason, branches[1].reason);
    for (const {reason} of branches) {
        assert.equal(reason.code, "storage_conflict");
        a.window.dispatch("unhandledrejection", {reason});
        await settle();
    }
    await f.advance(5000);
    assert.deepEqual(f.messages.map(m => m.type), ["ready", "request", "heartbeat"]);
    f.api.dispose();
});

test("only the named live view receives revisions, coalesced through startup and suspension", async () => {
    let accept;
    const items = [plan(), plan("b"), plan("preview", true)];
    const f = fixture(items, ({type, handle}) => type === "ready" && handle === "a"
        ? new Promise(done => accept = done) : {ok: true, value: null});
    const notify = f.api.storageChanged;
    assert.equal(notify("a", 2), true); // Before the guest connects.
    const events = [];
    let stop;
    const a = f.child();
    a.widget.on("ready", () => {
        events.push("ready");
        stop = a.widget.storage.onChange((...args) => events.push(args));
    });
    a.widget.on("resume", () => events.push("resume"));
    a.load();
    for (const i of [1, 2]) {
        const peer = f.child(i);
        peer.widget.storage.onChange(() => assert.fail("unrelated view notified"));
        peer.load();
    }
    await f.advance(16);
    for (const invalid of [0, -1, 1.5, NaN, Infinity, 2 ** 53, "99", {revision: 99}])
        assert.equal(notify("a", invalid), false);
    assert.equal(notify("missing", 5), false);
    assert.equal(notify("preview", 5), false);
    assert.equal(notify("a", 4), true);
    assert.equal(notify("a", 3), true);
    await settle();
    assert.deepEqual(events, []);
    accept({ok: true, value: null});
    await settle();
    assert.deepEqual(events, ["ready", [4]]);
    notify("a", 4);
    f.api.event("a", "suspend");
    for (const r of [5, 8, 6]) notify("a", r);
    await settle();
    assert.deepEqual(events, ["ready", [4]]);
    f.api.event("a", "resume");
    notify("a", 7);
    notify("a", 9);
    await settle();
    assert.deepEqual(events, ["ready", [4], "resume", [8], [9]]);
    stop();
    notify("a", 10);
    await settle();
    assert.equal(events.length, 5);
    assert.equal(f.messages.some(m => m.request), false);
    assert.throws(() => a.widget.storage.onChange(null), /Invalid/);
    for (let i = 0; i < 32; i++) a.widget.storage.onChange(() => {});
    assert.throws(() => a.widget.storage.onChange(() => {}), /Too many/);
    f.api.render(items.slice(1));
    assert.equal(notify("a", 11), false);
    assert.throws(() => a.widget.storage.onChange(() => {}), /Invalid/);
    f.api.dispose();
    assert.equal(notify("b", 12), false);
    assert.equal(f.tasks.size, 0);
});

test("removal before ready drops queued revisions and invalidates the old frame", async () => {
    let accept;
    const f = fixture([plan()], () => new Promise(done => accept = done));
    const a = f.child();
    a.widget.storage.onChange(() => assert.fail("removed frame notified"));
    a.load();
    await f.advance(16);
    f.api.storageChanged("a", 2);
    f.api.render([]);
    accept({ok: true, value: null});
    await settle();
    assert.deepEqual(f.messages.map(m => m.type), ["ready"]);
    assert.equal(f.tasks.size, 0);
    f.api.dispose();
});

test("only the confirmed storage.write conflict survives an unhandled rejection", async () => {
    for (const cause of ["conflict", "read", "uncertain", "forged", "other"]) {
        const f = fixture([plan()], ({request}) => {
            if (!request) return {ok: true, value: null};
            return cause === "uncertain" ? {ok: false, error: conflict.error} : conflict;
        });
        const a = f.child();
        a.load();
        await f.advance(16);
        const task = cause === "read" ? a.widget.storage.read() : a.widget.storage.write(0, 1);
        const error = await task.catch(reason => reason);
        assert.equal(error.message, conflict.error);
        assert.equal(error.code, ["read", "uncertain"].includes(cause) ? undefined : conflict.code);
        const reason = cause === "forged" ? Object.assign(new Error(error.message), {code: error.code})
            : cause === "other" ? new Error("Other") : error;
        a.window.dispatch("unhandledrejection", {reason});
        await f.advance(5000);
        assert.deepEqual(f.messages.map(m => m.type), ["ready", "request",
            cause === "conflict" ? "heartbeat" : "error"]);
        if (cause === "conflict") {
            assert.equal(f.frames[0].removed, undefined);
            a.window.dispatch("unhandledrejection", {reason: new Error("Unexpected")});
            await settle();
            assert.equal(f.messages.at(-1).type, "error");
        }
        f.api.dispose();
        assert.equal(f.tasks.size, 0);
    }
});
