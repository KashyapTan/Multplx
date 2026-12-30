import type { Manifest, Stored } from "../index";

const manifest: Manifest = {
    id: "weather", name: "Forecast", sdkVersion: 1, surfaces: ["widget"],
    sources: [{name: "public.weather", url: "https://example.org/forecast"}],
    permissions: ["public.weather"]
};
void manifest;

const local: Manifest = { id: "notes", name: "Notes", sdkVersion: 1, surfaces: ["widget"] };
const localVariants: Manifest[] = [local, {...local, permissions: []}, {...local, permissions: ["storage"]}];
void localVariants;
// @ts-expect-error Local storage does not allow arbitrary file access.
const badManifest: Manifest = {...local, permissions: ["file.read"]};
void badManifest;

const stats: Manifest = {
    ...local, permissions: ["private.stats"],
    privateSources: [{name: "private.stats", fields: ["count", "ready"]}]
};
void stats;
// @ts-expect-error A private source must request fields.
const empty: Manifest = {...stats, privateSources: [{name: "private.stats", fields: []}]};
void empty;
// @ts-expect-error Private declarations cannot choose a destination.
const routed: Manifest = {...stats, privateSources: [{name: "private.stats", fields: ["count"], url: "https://example.org/"}]};
void routed;

multplx.on("ready", async ({preview}) => {
    if (preview) return;
    const snapshot = await multplx.data.read("private.stats");
    const count: number | boolean | undefined = snapshot.data?.count;
    void count;
    // @ts-expect-error Selected fields cannot contain strings.
    const text: string = snapshot.data?.count;
    void text;
    // @ts-expect-error Only public feeds have an HTTP shorthand.
    await multplx.http.get("private.stats");
    // @ts-expect-error A read cannot choose fields or pass runtime arguments.
    await multplx.data.read("private.stats", {fields: ["another"]});
});

multplx.initialize(async context => {
    const state: Stored = await multplx.storage.read();
    if (context.preview) return;
    const unwatch = multplx.storage.onChange(revision => {
        void (revision > state.revision);
        // @ts-expect-error A storage notification never carries the document.
        void revision.value;
    });
    multplx.on("destroy", unwatch);
    await multplx.storage.write(state.revision, {status: "saved"});
    const stop = multplx.data.subscribe("git.changes", snapshot => {
        const reason: "project" | "unavailable" | undefined = snapshot.reason;
        void reason;
        snapshot.data?.modified.toFixed();
        // @ts-expect-error The aggregate projection carries no file contents.
        snapshot.data?.files;
    });
    multplx.on("destroy", stop);
    await multplx.http.get("public.weather");
    // @ts-expect-error Raw URLs are never operations.
    await multplx.http.get("https://example.org/forecast");
    // @ts-expect-error A command string is not a registered projection.
    await multplx.cli.run("git log");
    // @ts-expect-error No arbitrary request arguments.
    await multplx.http.get("public.weather", {query: "*"});
    // @ts-expect-error Unrecognized providers cannot be declared by the SDK.
    await multplx.data.read("unknown.report");
    // @ts-expect-error Writes require a concrete revision and JSON value.
    await multplx.storage.write("revision", undefined);
});
