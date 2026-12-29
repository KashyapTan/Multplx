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
