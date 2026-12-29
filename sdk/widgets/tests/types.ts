import type { Manifest, Stored } from "../index";

const manifest: Manifest = {
    id: "weather", name: "Forecast", sdkVersion: 1, surfaces: ["widget"],
    sources: [{name: "public.weather", url: "https://example.org/forecast"}],
    permissions: ["public.weather"]
};
void manifest;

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
    const stop = multplx.data.subscribe("jira.assigned", snapshot => {
        snapshot.data?.issues.map(issue => issue.key);
        // @ts-expect-error The issue projection carries no scoreboard data.
        snapshot.data?.games;
    });
    multplx.on("destroy", stop);
    await multplx.http.get("public.weather");
    // @ts-expect-error Raw URLs are never operations.
    await multplx.http.get("https://example.org/forecast");
    // @ts-expect-error A command string is not a registered projection.
    await multplx.cli.run("git log");
    // @ts-expect-error No arbitrary Jira JQL payloads.
    await multplx.mcp.call("jira.assigned", {query: "*"});
    // @ts-expect-error Writes require a concrete revision and JSON value.
    await multplx.storage.write("revision", undefined);
});
