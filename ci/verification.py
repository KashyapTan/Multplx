"""Bind a completed PR check to its exact merge inputs. On any miss run hosted CI."""
import base64
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

REPO = "KashyapTan/Multplx"
MAC_BEGIN, MAC_END = "<!-- multplx-native:start -->", "<!-- multplx-native:end -->"
NAMESPACE = "multplx-mac-v1"
STAGES = ("format", "clippy", "rust-tests", "platform-package", "contracts", "mac-relink",
          "swift-lint", "ui-guards", "coverage-guards", "mac-distribution", "host-e2e",
          "mac-app", "swift-tests", "ui-workspace-1", "ui-chat", "ui-workspace-2", "swift-coverage")


# Each worker uses its own source, Cargo/SwiftPM products and test home.
# Every stage belongs to exactly one worker. Keep the foreground exclusive.
MAC_LANES = {
    "app": ("swift-lint", "ui-guards", "coverage-guards", "mac-app", "swift-tests",
            "ui-workspace-1", "ui-chat", "ui-workspace-2", "swift-coverage"),
    "host": ("mac-distribution", "host-e2e"),
    "cli": ("format", "clippy", "rust-tests", "platform-package", "contracts", "mac-relink"),
}


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


def inventory():
    return hashlib.sha256(git("ls-tree", "-r", "HEAD", "macos/UITests", "macos/Tests",
                              "macos/check-ui-results.py", "macos/swift_coverage.py").encode()).hexdigest()


def receipt(tree, head, tools):
    return json.dumps(dict(version=1, repository=REPO, head=head, tree=tree, tests=inventory(),
                           passed=list(STAGES), tools=tools, created=int(time.time())),
                      sort_keys=True, separators=(",", ":")).encode()


def sign(data, key):
    signature = subprocess.check_output(["ssh-keygen", "-Y", "sign", "-f", key, "-n", NAMESPACE], input=data)
    return "mx-mac-v1 " + " ".join(base64.b64encode(part).decode() for part in (data, signature))


def update_body(body, report):
    begin, end = MAC_BEGIN, MAC_END
    block = f"{begin}\n{report}\n{end}"
    if begin not in body and end not in body:
        return body.rstrip() + "\n\n" + block
    if body.count(begin) != 1 or body.count(end) != 1 or body.index(begin) >= body.index(end):
        raise ValueError("Ambiguous native verification section, leaving the PR untouched")
    return body.partition(begin)[0] + block + body.partition(end)[2]


def valid_mac(body, keys, tree, head):
    if not keys.strip():
        return False
    rows = [line.split() for line in body.splitlines() if line.startswith("mx-mac-v1 ")]
    if len(rows) != 1 or len(rows[0]) != 3 or len("".join(rows[0])) > 16384:
        return False
    try:
        raw, signature = (base64.b64decode(s, validate=True) for s in rows[0][1:])
        with tempfile.TemporaryDirectory() as directory:
            allowed, sig = Path(directory) / "allowed", Path(directory) / "sig"
            allowed.write_text(keys.strip() + "\n")
            sig.write_bytes(signature)
            subprocess.run(["ssh-keygen", "-Y", "verify", "-f", allowed, "-I", "multplx-mac",
                            "-n", NAMESPACE, "-s", sig], input=raw, capture_output=True, check=True, timeout=10)
        record = json.loads(raw)
        expected = json.loads(receipt(tree, head, record["tools"]))
        return (0 <= expected.pop("created") - record.pop("created") < 86400 and record == expected
                and all(record["tools"][k] for k in ("swift", "xcode", "macos", "arch")))
    except (ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError):
        return False


def proof(number, tree, base, head, keys):
    # Short, bounded job name. Key rotation invalidates existing evidence too.
    fields = [REPO, number, tree, base, head, keys.strip()]
    return hashlib.sha256(json.dumps(fields).encode()).hexdigest()


def api(path):
    return json.loads(subprocess.check_output(["gh", "api", f"repos/{REPO}/{path}"], timeout=12))


def reusable(event, tree, parents, keys):
    if (len(parents) != 2 or event.get("forced") or event["before"] != parents[0]
            or event["after"] != os.environ["GITHUB_SHA"] or git("rev-parse", "HEAD") != event["after"]):
        return False
    base, head = parents
    prs = api(f"commits/{event['after']}/pulls")
    matches = [p for p in prs if p["merged_at"] and p["merge_commit_sha"] == event["after"]
               and p["base"]["ref"] == "main" and p["base"]["sha"] == base
               and p["head"]["sha"] == head and p["head"]["repo"]["full_name"] == REPO]
    if len(matches) != 1:
        return False
    label = "Verified PR " + proof(matches[0]["number"], tree, base, head, keys)
    runs = api(f"actions/workflows/ci.yml/runs?event=pull_request&head_sha={head}&per_page=10")
    for run in runs["workflow_runs"]:
        if (run["head_sha"] != head or run["event"] != "pull_request" or run["path"] != ".github/workflows/ci.yml"
                or run["head_repository"]["full_name"] != REPO or run["conclusion"] != "success"
                or run["status"] != "completed" or run["updated_at"] > matches[0]["merged_at"]):
            continue
        jobs = api(f"actions/runs/{run['id']}/jobs?per_page=100")
        if any(j["name"] == label and j["conclusion"] == "success" for j in jobs["jobs"]):
            print(f"Reusing verified PR run {run['id']} for tree {tree}")
            return True
    return False


def affected(paths):
    # Work from the full merge diff including both sides of renames. Unrecognized
    # paths and empty diffs retain all gates. Runtime instructions are compiled
    # into Rust host tests, unlike presentation-only Swift source changes.
    files = set(paths) - {""}
    def presentation(path):
        return ((path.startswith(("macos/Sources/", "macos/Tests/MultplxTests/", "macos/UITests/"))
                 and path.endswith(".swift")) or (path.startswith("docs/") and path.endswith(".md"))
                or path in ("CONTRIBUTING.md", "README.md"))
    rust = not files or any(not presentation(path) for path in files)
    portable = not files or any(not presentation(path) and path != "macos/Runtime/AGENTS.md" for path in files)
    swift = rust or any(path.startswith("macos/") for path in files)
    return dict(rust=rust, portable=portable, swift=swift)


def plan():
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_bytes())
    keys = os.environ.get("MAC_SIGNERS", "")
    tree = git("rev-parse", "HEAD^{tree}")
    parents = git("show", "-s", "--format=%P").split()
    event_name = os.environ["GITHUB_EVENT_NAME"]
    manual = event_name == "workflow_dispatch"
    out = dict(reuse=False, **affected([]), label="Verified manual run" if manual else "Verified main")
    summary = ["Full native suite requested." if manual else "Automated regression tests use Linux only."]
    canonical = os.environ["GITHUB_REPOSITORY"] == REPO
    if os.environ["GITHUB_EVENT_NAME"] == "pull_request":
        pr = event["pull_request"]
        head, base = pr["head"]["sha"], pr["base"]["sha"]
        if len(parents) != 2 or parents[1] != head or git("rev-parse", "HEAD") != os.environ["GITHUB_SHA"]:
            raise ValueError("Unexpected pull request merge checkout")
        if parents[0] == base:
            paths = subprocess.check_output(["git", "diff", "--no-renames", "--name-only", "-z", base, "HEAD"],
                                            text=True, errors="replace").split("\0")
            out.update(affected(paths))
        else:
            summary.append("Base changed during scheduling. Run all Linux checks and disable release reuse.")
        attested = (canonical and pr["head"]["repo"]["full_name"] == REPO and pr["base"]["ref"] == "main"
                    and valid_mac(pr.get("body") or "", keys, tree, head))
        summary.append("Verified signed native test result." if attested else
                       "No signed full-suite receipt. The Native Mac verification check tracks the local report separately.")
        out["label"] = ("Verified PR " + proof(event["number"], tree, base, head, keys)
                        if parents[0] == base else "PR checks on changed base")
    elif event_name == "push" and canonical:
        try:
            out["reuse"] = reusable(event, tree, parents, keys)
        except (ValueError, TypeError, KeyError, OSError, subprocess.SubprocessError):
            print("No verifiable PR result. Running Linux regression checks.")
    out["hosts"] = ["ubuntu-latest", "macos-latest"] if manual else ["ubuntu-latest"]
    if out["reuse"]:
        summary.append("Reusing exact PR verification. Building release packages.")
    if "GITHUB_STEP_SUMMARY" in os.environ:
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as report:
            print("\n\n".join(summary), file=report)
    print(out)
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        for key, value in out.items():
            print(f"{key}={value if isinstance(value, str) else json.dumps(value)}", file=output)


if __name__ == "__main__":
    plan()
