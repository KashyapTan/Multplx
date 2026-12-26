"""Collect LLVM executable source lines on each Mac and check their union in CI."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parent
SOURCES = ROOT / "Sources"
SUITES = ("unit", "workspace-1", "workspace-2", "chat")
MINIMUM = 85
# Require these integration boundaries even if discovery itself regresses.
REQUIRED_TESTS = {
    "MultplxTests.packagedRuntimeServesPrivateSnapshotsWithoutShell()",
    "MultplxTests.NativeHostTests.realPipeHandshake()",
    "MultplxTests.NativeBoundaryTests.agentCodeHasNoTerminalOrLegacyProviderRoute()",
    "HostBridgeTests.BridgeTests.testRealProcessReconnectAndScopedQuit(operation:)",
}


def inventory():
    digest = hashlib.sha256()
    sizes = {}
    for path in sorted(SOURCES.rglob("*.swift")):
        name = path.relative_to(SOURCES).as_posix()
        text = path.read_text()
        digest.update(name.encode() + b"\0" + text.encode() + b"\0")
        # The embedded Metal source is a string literal with no Swift counters.
        # Any executable Swift added here must participate in coverage.
        if name == "Multplx/GraphAtlasShader.swift" and re.fullmatch(
            r'(?://[^\n]*\n)*enum GraphAtlasShader\s*\{\s*static let source = """'
            r'(?:(?!""").)*"""\s*\}\s*', text, re.S
        ) and "\\(" not in text:
            continue
        sizes[name] = len(text.splitlines())
    return digest.hexdigest(), sizes


def lines_from_lcov(lcov):
    # LLVM's LF/LH and JSON summaries can count a line once per nested closure.
    # Use the source coordinates LLVM emits in its DA records instead.
    files = {}
    current = None
    for row in lcov.splitlines():
        if row.startswith("SF:"):
            name = Path(row[3:]).relative_to(SOURCES).as_posix()
            if current is not None or name in files:
                raise ValueError(f"Duplicate or incomplete LCOV record for {name}")
            current = files[name] = {"hit": [], "miss": []}
        elif row.startswith("DA:"):
            line, count = map(int, row[3:].split(","))
            if current is None or count < 0:
                raise ValueError(f"Invalid LCOV row: {row}")
            current["hit" if count else "miss"].append(line)
        elif row == "end_of_record":
            current = None
    if current is not None:
        raise ValueError("Truncated LCOV")
    return files


def validate(report, suite, digest, sizes):
    if os.environ.get("GITHUB_SHA") and report.get("commit") != os.environ["GITHUB_SHA"]:
        raise ValueError(f"{suite}: missing or mismatched commit")
    if report["suite"] != suite or report["sources"] != digest:
        raise ValueError(f"{suite}: wrong suite or Swift source revision")
    files = report["files"]
    expected = set(sizes)
    # Only SwiftPM lacks MULTPLX_UI_TESTS. Require both files on every
    # signed shard and keep all their counters in the combined inventory.
    if suite == "unit":
        for name in ("Multplx/NativeUITestHome.swift", "Multplx/CompanionGitHubFixture.swift"):
            if name in expected and name not in files:
                text = (SOURCES / name).read_text().strip().splitlines()
                if (text and text[0] == "#if MULTPLX_UI_TESTS" and text[-1] == "#endif"
                        and all(not line.lstrip().startswith("#") for line in text[1:-1])):
                    expected.remove(name)
    if set(files) != expected:
        raise ValueError(f"{suite}: missing or unexpected Swift files: {sorted(set(files) ^ expected)}")
    for name, data in files.items():
        lines = data["hit"] + data["miss"]
        if (not lines or len(lines) != len(set(lines))
                or any(type(n) is not int or not 1 <= n <= sizes[name] for n in lines)):
            raise ValueError(f"{suite}: invalid or empty executable line map for {name}")
    if not any(data["hit"] for data in files.values()):
        raise ValueError(f"{suite}: no Swift code exercised")


def unit_binaries(products):
    # SwiftPM emits either one combined test bundle or one per test target.
    def binary(target):
        return products / f"{target}.xctest" / "Contents/MacOS" / target

    combined = binary("MultplxPackageTests")
    if combined.is_file():
        return [combined]
    targets = [binary(path.name) for path in sorted((ROOT / "Tests").glob("*Tests")) if path.is_dir()]
    if not targets or not all(path.is_file() for path in targets):
        raise ValueError(f"Missing Swift test bundles in {products}")
    return targets


def collect(suite, binary, profile, destination, additional=()):
    digest, sizes = inventory()
    # The service entry point is a separate executable. Include its coverage
    # map even when the foreground-only suite never registers the service.
    service = (binary.parents[3] if suite == "unit" else binary.parent) / "MultplxService"
    lcov = subprocess.check_output([
        "xcrun", "llvm-cov", "export", "-format=lcov", "-instr-profile", profile, binary,
        *(arg for obj in (*additional, service) for arg in ("-object", obj)), SOURCES
    ], text=True)
    report = {
        "suite": suite, "sources": digest, "commit": os.environ.get("GITHUB_SHA"), "files": lines_from_lcov(lcov),
        "toolchain": subprocess.check_output(["xcrun", "swiftc", "--version"], text=True).splitlines()[0],
    }
    validate(report, suite, digest, sizes)
    destination.write_text(json.dumps(report) + "\n")


def verify_swift_tests(discovered, results):
    # A GUI test can exit the test process before Swift Testing emits a failure.
    # Require the complete xUnit result and an actual packaged-runtime test.
    expected = sorted(line.replace("/", ".") for line in discovered.splitlines()
                      if re.match(r"^\w+Tests\.", line))
    cases = list(ET.parse(results).iter("testcase"))
    names = [f'{case.attrib["classname"]}.{case.attrib["name"]}' for case in cases]
    actual = sorted(names)
    if actual != expected or any(case.find("failure") is not None or case.find("error") is not None for case in cases):
        raise ValueError(f"Swift test results failed or incomplete. Expected {len(expected)}, found {len(cases)}.")
    skipped = {name for name, case in zip(names, cases) if case.find("skipped") is not None}
    if skipped:
        raise ValueError(f"Unexpected skipped tests: {sorted(skipped)}")
    missing = REQUIRED_TESTS - set(names)
    if missing:
        raise ValueError(f"Missing private host checks: {sorted(missing)}")
    print(f"Swift Testing passed all {len(cases)} discovered tests.\n")


def unit(directory):
    print("### SwiftPM unit and integration coverage")
    discovered = subprocess.check_output([ROOT / "test.sh", "--skip-build", "list"], text=True)
    verify_swift_tests(discovered, directory / "swift.xml")
    path = Path(subprocess.check_output(["swift", "test", "--package-path", ROOT, "--show-codecov-path"],
                                        text=True).strip())
    shutil.copyfile(path, directory / "multplx-swift-coverage.json")
    binary, *additional = unit_binaries(path.parent.parent)
    collect("unit", binary, path.parent / "default.profdata", directory / "multplx-swift-unit.json", additional)
    summaries = [f["summary"] for unit in json.loads(path.read_text())["data"] for f in unit["files"]
                 if Path(f["filename"]).is_relative_to(SOURCES)]
    for key, label in [("lines", "mapped lines"), ("functions", "functions")]:
        hits = sum(s[key]["covered"] for s in summaries)
        total = sum(s[key]["count"] for s in summaries)
        print(f"- LLVM {label} covered {hits:,} / {total:,} ({hits/total:.2%})")
    print("\nNested closures can count a line multiple times here. The combined gate counts each executable line once.")


def union(reports, digest, sizes):
    for suite in SUITES:
        validate(reports[suite], suite, digest, sizes)
    if len({reports[s]["toolchain"] for s in SUITES}) != 1:
        raise ValueError("Swift toolchains differ between suites")
    rows = {}
    for name in sizes:
        measured, hit = set(), set()
        for suite in SUITES:
            if name not in reports[suite]["files"]:
                continue  # validate() permits only the two fully guarded UI sources in SwiftPM.
            data = reports[suite]["files"][name]
            measured.update(data["miss"])
            hit.update(data["hit"])
        # Never discard debug-only lines optimized away in release or vice versa.
        rows[name] = (len(hit), len(measured | hit))
    return rows


def check(directory):
    reports = {suite: json.loads((directory / f"multplx-swift-{suite}.json").read_text()) for suite in SUITES}
    rows = union(reports, *inventory())
    print("### Swift executable line coverage")
    print(reports["unit"]["toolchain"], "\n")
    for suite, report in reports.items():
        files = list(report["files"].values())
        hits = sum(len(f["hit"]) for f in files)
        total = hits + sum(len(f["miss"]) for f in files)
        print(f"- {suite} covered {hits:,} / {total:,} lines ({hits/total:.2%})")
    hits = sum(h for h, _ in rows.values())
    total = sum(t for _, t in rows.values())
    print(f"\n**Combined {hits:,} / {total:,} ({hits/total:.2%}). Required {MINIMUM}%.**")
    print("Each executable source line counts once across SwiftPM and all XCUITest shards.\n")
    print("| Source | Covered | Measured | Missed | Coverage |\n| --- | ---: | ---: | ---: | ---: |")
    for name, (h, t) in sorted(rows.items(), key=lambda item: item[1][0] - item[1][1]):
        print(f"| {name} | {h} | {t} | {t-h} | {h/t:.2%} |")
    if hits * 100 < total * MINIMUM:
        sys.exit(f"Swift line coverage below {MINIMUM}% ({hits}/{total})")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    export = commands.add_parser("collect")
    export.add_argument("suite", choices=(*SUITES[1:], "workspace"))
    export.add_argument("binary", type=Path)
    export.add_argument("profile", type=Path)
    export.add_argument("destination", type=Path)
    commands.add_parser("unit").add_argument("directory", type=Path)
    commands.add_parser("check").add_argument("directory", type=Path)
    args = parser.parse_args()
    if args.command == "collect":
        collect(args.suite, args.binary, args.profile, args.destination)
    elif args.command == "unit":
        unit(args.directory)
    else:
        check(args.directory)
