import { spawnSync } from "node:child_process";
import { lstatSync, readlinkSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

// A source checkout keeps Pi assets below the owner of bin, state and config.
// Flat releases and seeded private homes continue to own their own state.
export function multplxRoot(extensionUrl: string): string {
  const assets = resolve(dirname(fileURLToPath(extensionUrl)), "../..");
  const bin = resolve(assets, "bin");
  if (assets.endsWith("/cli/Runtime") &&
      lstatSync(bin, { throwIfNoEntry: false })?.isSymbolicLink() &&
      readlinkSync(bin) === "../../bin") {
    return resolve(assets, "../..");
  }
  return assets;
}

const operationalInputScript =
  process.env.MX_OPERATIONAL_INPUT_SCRIPT ||
  resolve(dirname(fileURLToPath(import.meta.url)), "../../../bin/mx-operational-input.sh");

export const MULTPLX_CURRENT_OPERATIONAL_KINDS = [
  "session-start",
  "watcher",
  "turn-end-guard",
  "away-supervisor",
  "from-parent",
  "launch-brief",
] as const;

export type MultplxCurrentOperationalKind =
  (typeof MULTPLX_CURRENT_OPERATIONAL_KINDS)[number];

function runOperationalInputCommand(
  command: "encode" | "classify" | "kind",
  content: string,
  kind?: MultplxCurrentOperationalKind,
): string | undefined {
  const args = command === "encode" ? [command, kind ?? ""] : [command];
  const result = spawnSync(operationalInputScript, args, {
    encoding: "utf8",
    input: content,
    maxBuffer: 1024 * 1024,
  });
  if (result.status !== 0) return undefined;
  return command === "classify" ? result.stdout.replace(/\n$/, "") : result.stdout;
}

export function encodeMultplxOperationalInput(
  kind: MultplxCurrentOperationalKind,
  content: string,
): string {
  const encoded = runOperationalInputCommand("encode", content, kind);
  if (encoded === undefined) {
    throw new Error(`could not encode Multplx operational input kind ${kind}`);
  }
  return encoded;
}

export function classifyMultplxOperationalText(content: string): string | undefined {
  return runOperationalInputCommand("classify", content);
}

export function classifyMultplxCurrentOperationalText(
  content: string,
): string | undefined {
  return runOperationalInputCommand("kind", content);
}
