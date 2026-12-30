"""Reconstruct a previous-main launcher in the hosted test tap, without running old build scripts."""

import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys


def unavailable(reason):
    print(f"Previous-main cask transition unavailable ({reason}). Keeping custom install checks.", file=sys.stderr)
    sys.exit(0)


def git(*args):
    return subprocess.check_output(
        ["git", "--no-replace-objects", *args],
        env={"PATH": os.environ["PATH"], "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": "",
             "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"},
    )


def blob(commit, path):
    entry = git("ls-tree", commit, "--", path)
    if not entry:
        return None
    if not entry.startswith(b"100644 blob "):
        sys.exit(f"Expected a regular file at {path}")
    return git("cat-file", "blob", f"{commit}:{path}")


repo = "KashyapTan/Multplx"
env = os.environ
if env.get("GITHUB_REPOSITORY") != repo or env.get("GITHUB_EVENT_NAME") not in ("pull_request", "push"):
    unavailable("unsupported repository or event")
scratch = Path(sys.argv[1]).resolve(strict=True)
root = sys.argv[2]
event_path = Path(env["GITHUB_EVENT_PATH"])
if (scratch.parent != Path(env["RUNNER_TEMP"]).resolve(strict=True) or not scratch.name.startswith("brew.")
        or not re.fullmatch(r"http://127\.0\.0\.1:[0-9]+", root)
        or (scratch / "http").is_symlink() or not (scratch / "http").is_dir()
        or not event_path.is_absolute() or not event_path.is_file() or event_path.is_symlink()
        or not event_path.resolve(strict=True).is_relative_to(scratch.parent)):
    sys.exit("Unexpected Homebrew fixture paths")
event = json.loads(event_path.read_bytes())
head = env["GITHUB_SHA"]
if (event["repository"]["full_name"] != repo or git("rev-parse", "HEAD").decode().strip() != head
        or git("rev-parse", "--is-shallow-repository") != b"false\n"):
    sys.exit("Expected a full checkout of the triggering commit")

if env["GITHUB_EVENT_NAME"] == "pull_request":
    pr = event["pull_request"]
    base = pr["base"]
    if base["repo"]["full_name"] != repo or env["GITHUB_REF"] != f"refs/pull/{event['number']}/merge":
        sys.exit("Unexpected pull request checkout")
    if base["ref"] != "main":
        unavailable("not a PR to main")
    prior = base["sha"]
    if git("show", "-s", "--format=%P", "HEAD").decode().split() != [prior, pr["head"]["sha"]]:
        sys.exit("Checkout does not match the PR merge parents")
else:
    if event["ref"] != "refs/heads/main" or env["GITHUB_REF"] != event["ref"] or event["after"] != head:
        sys.exit("Expected the triggering main push")
    prior = event["before"]

# Select from HEAD's immutable first-parent chain before passing any revision to Git.
history = git("rev-list", "--first-parent", "HEAD").decode().splitlines()
if not re.fullmatch("[0-9a-f]{40}", prior):
    sys.exit("Invalid previous-main commit")
if prior not in history[1:]:
    unavailable("no earlier first-parent commit")
version = str(len(history) - history.index(prior))
template_path = "packaging/homebrew/multplx-app.rb.in"
template = blob(prior, template_path)
source = blob(prior, "macos/Packaging/Discovery.swift")
if template is None and source is None and not git("rev-list", "-1", prior, "--", template_path):
    unavailable("before the companion cask")
if not template or not source or not template.startswith(b'cask "multplx-app" do\n'):
    sys.exit("Incomplete previous-main cask")
digest = hashlib.sha256(source).hexdigest()
cask = template.decode()
for key, value in [("version", version), ("sha256", digest), ("url", f"{root}/prior/Discovery.swift")]:
    token = f"@{key.upper()}@"
    if cask.count(token) != 1 or f'  {key} "{token}"' not in cask.splitlines():
        sys.exit(f"Unexpected previous-main cask {key}")
    cask = cask.replace(token, value)

(scratch / "prior").mkdir()
(scratch / "http" / "prior").mkdir()
(scratch / "prior" / "cask.rb").write_text(cask)
(scratch / "http" / "prior" / "Discovery.swift").write_bytes(source)
print(f"Reconstructed previous-main cask {version} from {prior}, "
      f"template SHA256 {hashlib.sha256(template).hexdigest()}, Swift SHA256 {digest}", file=sys.stderr)
print(version)
