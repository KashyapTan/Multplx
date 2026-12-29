import { build } from "esbuild";
import { mkdir, readFile, readdir, writeFile } from "node:fs/promises";

// Developer-only packaging. The app receives the runnable HTML and optional editable source.
await mkdir("dist", { recursive: true });
for (const name of (await readdir("examples")).sort()) {
    const folder = "examples/" + name;
    const read = file => readFile(folder + "/" + file, "utf8");
    const manifest = JSON.parse(await read("manifest.json"));
    const template = await read("index.html");
    const typescript = await read("main.ts");
    const result = await build({
        entryPoints: [folder + "/main.ts"],
        bundle: true, format: "iife", platform: "browser", target: "safari17",
        minify: true, legalComments: "none", write: false
    });
    const html = template.trimEnd() + "\n<script>" + result.outputFiles[0].text + "</script>";
    const source = JSON.stringify({ "index.html": template, "main.ts": typescript });
    for (const field of [html, source]) {
        if (Buffer.byteLength(field) > 192 * 1024 || Buffer.byteLength(JSON.stringify(field)) > 384 * 1024)
            throw new Error(name + " exceeds the widget package budget");
    }
    const payload = JSON.stringify({ manifest, html, source });
    await writeFile("dist/" + name + ".json", payload + "\n");
    console.log(name, Buffer.byteLength(html), "bytes of runnable HTML");
}
