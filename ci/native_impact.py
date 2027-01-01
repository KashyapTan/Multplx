"""Select local platform checks. Linux owns the complete portable test partition."""
from pathlib import Path
import re
import runpy
import subprocess

from verification import git

SMOKE = "testPackagedRuntimeOpensChatAndWorkspace"
# Cross-feature journeys. Swift unit and integration suites run as a whole for
# production changes, including callers outside the directories named here.
JOURNEYS = (
    ("^(WorkspaceToolbar|AstraPointerHover)$", ("testChatKeepsItsNavigation", "testLightSystemKeepsLightHeader")),
    ("^AstraPointerHover$", ("testInlineDiagrams",)),
    ("^Status(Menu|Panel|PopupWindow)$", ("testMenuBarActivityAndReopen", "testMenuBarActivityStays")),
    ("github|pullrequest", ("testSessionPullRequests", "testGitHubCLIAccounts")),
    ("artifact|visualization|markdown|chatreader", ("testInlineDiagrams", "testChatAppearanceChanges")),
    ("composer|chat|message|transcript", ("testConsecutiveReplies",)),
    ("^(ChatReference(View)?|ComposerInvocation)$", ("testThreadReferences", "testIndividualThreadsStayIndependent")),
    ("^ComposerPromptSuggestion$|^MessageComposer$", ("testPromptSuggestionFollowsMain",)),
    ("^Chat(QueueComposer|ActivityIndicator|TurnActivity|WorkView|View)$", ("testChatActivityFollows",)),
    ("^Agent(RailSubagents|Threads?|ThreadRail|ThreadSplit|ThreadsSidebar)$", ("testIndividualThreadDelegates",)),
    ("^AgentThreadsSidebar$", ("testThreadReferences",)),
    ("^Chat(MessageView|Transcript)$|^MessageComposer$", ("testAskInSideChatQuotes",)),
    ("project|checkout", ("testProjectsRegister",)),
    ("settings|runtimesetup|preferences", ("testSettingsSections",)),
    ("provider|account|^model|modelsettings", ("testConnectProviders",)),
    ("approval|permission|security", ("testApplicationApprovals",)),
    ("orbit|graph", ("testOrbitFocus",)),
    ("^widget|widgetsettings", ("testTaskTileCorners",)),
    ("^DraftsQueuesWidget$", ("testIndividualThreadsStayIndependent", "testWorkerQueueSteer", "testTaskTileCorners")),
    ("^WorkerThread$", ("testIndividualThreadsStayIndependent", "testWorkerModelAndEffort", "testConnectProviders")),
    ("library|skill|mcp", ("testToolDiscovery",)),
    ("task|worker|agent", ("testOpenTaskBoard",)),
    ("history|sidebar|thread", ("testActiveChatKeepsDraft",)),
)


def method_lines(source):
    # XCTest methods and extension helpers use one indentation level.
    # Nested local functions belong to their enclosing method.
    current = None
    for i, line in enumerate(source.splitlines(), 1):
        declaration = re.match(r'^    (?:[\w@]+ )*func (\w+)\(', line)
        if declaration:
            current = declaration[1]
        if current:
            yield i, current, line
        if line == "    }" or (declaration and line.rstrip().endswith("}")):
            current = None


def changed_methods(source, ranges):
    return {name for i, name, _ in method_lines(source) if any(lo <= i < hi for lo, hi in ranges)}


def test_callers(changed, sources):
    # Follow callers across test extensions. Treat overloads conservatively.
    callers = {}
    for source in sources:
        for _, name, line in method_lines(source):
            for call in re.findall(r"\b(\w+)\s*[({]", line):
                callers.setdefault(call, set()).add(name)
    affected = set(changed)
    pending = list(changed)
    while pending:
        for caller in callers.get(pending.pop(), ()):
            if caller not in affected:
                affected.add(caller)
                pending.append(caller)
    return {name for name in affected if name.startswith("test")}


def changed_ui(base, path):
    if not Path(path).is_file():
        return set()
    diff = git("diff", "--unified=0", "--no-renames", base, "HEAD", "--", path)
    ranges = [(int(start), int(start) + max(1, int(count or 1)))
              for start, count in re.findall(r"^@@ -[0-9,]+ \+(\d+)(?:,(\d+))? @@", diff, re.M)]
    return changed_methods(Path(path).read_text(), ranges)


def select(files, available, methods):
    files = set(files)
    if not files:
        raise ValueError("No changes against the selected base")
    # Pure guides and Linux-only behavior checks do not need a desktop.
    cli_assets = {p for p in files if p.startswith(("cli/Runtime/", "bin/"))}
    native = cli_assets | {p for p in files if p.startswith(("macos/", "crates/", "Cargo.", "rust-toolchain",
              "packaging/", "ci/mac", "ci/native", "ci/preflight", "ci/verification", ".github/workflows/"))}
    unknown = {p for p in files - native if not p.startswith(("docs/", "tests/", "ci/", ".github/"))
               and not p.endswith(".md")}
    shared = bool(unknown or any(p.startswith(("Cargo.", "rust-toolchain", "macos/Package",
                  "macos/Sources/HostBridge/", "macos/Sources/PowerLease/", "macos/Sources/ScrollChrome/",
                  "crates/multplx-host/src/", "crates/multplx-domain/src/", "crates/multplx-core/src/",
                  "crates/multplx-services/src/"))
                  for p in native))
    app = shared or any(p.startswith(("macos/", "ci/mac", "ci/native", "ci/preflight", "ci/verification",
                                        ".github/workflows/")) for p in native)
    groups = {}
    ui = set(methods)
    if app:
        checks = ["ui-guards", "coverage-guards", "swift-lint", "mac-app"]
        if shared or any(p.startswith(("macos/Sources/", "macos/Tests/", "macos/test.sh",
                                      "macos/test-bundle.sh", "macos/Packaging/")) for p in native):
            checks.append("swift-tests")
        ui.add(SMOKE)
        production = [Path(p).stem for p in native if p.startswith("macos/Sources/")]
        for pattern, prefixes in JOURNEYS:
            if any(re.search(pattern, stem, re.I) for stem in production):
                for prefix in prefixes:
                    matching = {name for name in available if name.startswith(prefix)}
                    if not matching:
                        raise ValueError(f"Update missing UI dependency {prefix}")
                    ui.update(matching)
        if shared or any(not any(re.search(pattern, stem, re.I) for pattern, _ in JOURNEYS)
                         for stem in production):
            ui.update(name for name in available if name.startswith(("testSettingsSections", "testConsecutiveReplies")))
        if ui - available:
            raise ValueError(f"Missing selected UI tests: {ui - available}")
        groups["app"] = checks + ["ui-selected"]
    if any(p.startswith(("Cargo.toml", "Cargo.lock", "macos/build.sh", "macos/Packaging/", "macos/test-bundle.sh",
                         "packaging/homebrew/", "macos/Info.plist")) for p in native):
        groups["host"] = ["mac-distribution"]
    if shared or any(p.startswith("crates/") for p in native):
        groups["cli"] = ["rust-selected"]
    if cli_assets:
        groups.setdefault("cli", []).extend(["platform-package", "contracts"])
    return groups, sorted(ui)


def impact(base):
    if not re.fullmatch("[0-9a-f]{40}", base):
        raise ValueError("Expected a resolved comparison commit")
    subprocess.run(["git", "merge-base", "--is-ancestor", base, "HEAD"], check=True)
    paths = set(git("diff", "--name-only", "--no-renames", "-z", base, "HEAD").split("\0")) - {""}
    harness = runpy.run_path("macos/check-ui-results.py")
    available = {s[:-2] for names in harness["inventory"](Path("macos/UITests")).values() for s in names}
    methods = set()
    for path in paths:
        if path.startswith("macos/UITests/") and path.endswith(".swift"):
            methods.update(changed_ui(base, path))
    if methods:
        sources = (path.read_text() for path in Path("macos/UITests").rglob("*.swift"))
        methods = test_callers(methods, sources)
    return select(paths, available, methods)


def rust_commands(base):
    # Cargo resolves features and dependencies. Also test downstream library
    # crates when their input changes. Linux still runs all workspace tests.
    import json
    import shlex
    files = git("diff", "--name-only", "--no-renames", "-z", base, "HEAD").split("\0")
    packages = json.loads(subprocess.check_output(["cargo", "metadata", "--no-deps", "--locked",
                                                  "--format-version", "1"]))["packages"]
    libraries, integrations = set(), set()
    for package in packages:
        folder = Path(package["manifest_path"]).parent.relative_to(Path.cwd()).as_posix() + "/"
        for path in files:
            if not path.startswith(folder):
                continue
            test = next((target for target in package["targets"] if "test" in target["kind"]
                         and Path(target["src_path"]) == Path(path).resolve()), None)
            if test and path.endswith(".rs"):
                integrations.add((package["name"], test["name"]))
            else:
                libraries.add(package["name"])
    if (not libraries and not integrations) or any(p.startswith(("Cargo.", "rust-toolchain")) for p in files):
        libraries.update(p["name"] for p in packages)
    while True:
        dependents = {p["name"] for p in packages if any(d["name"] in libraries for d in p["dependencies"])}
        if dependents <= libraries:
            break
        libraries.update(dependents)
    commands = []
    for package in packages:
        if package["name"] in libraries:
            kinds = {kind for t in package["targets"] for kind in t["kind"]}
            targets = (["--lib"] if "lib" in kinds else []) + (["--bins"] if "bin" in kinds else [])
            if targets:
                commands.append(["-p", package["name"], *targets])
    commands += [["-p", name, "--test", test] for name, test in sorted(integrations)]
    if not commands:
        raise ValueError("No native Rust targets selected")
    return "\n".join(shlex.join(["cargo", "test", "--locked", *args]) for args in commands)
