"""Produce and check a PR's native report. Signature verification is separate."""
import json
import os
from pathlib import Path
import re

from native_impact import impact
from verification import MAC_BEGIN, MAC_END, MAC_LANES, git

HEADING = "### Native Mac verification"


def no_changes(base, head):
    return f"{HEADING}\n\nNo native changes in `{base}` → `{head}`. Linux checks apply."


def render(head, tree, base, groups, methods, elapsed, tools, timings, signed=None):
    checks = [s for stages in groups.values() for s in stages]
    scope = "affected" if base else "full"
    report = (f"{HEADING}\n\nPassed {len(checks)} {scope} stages in {elapsed // 60}m {elapsed % 60}s "
              f"on macOS {tools['macos']} ({tools['arch']}) with {tools['xcode'].splitlines()[0]}.\n\n"
              f"Commit `{head}` · tree `{tree}`\n\n"
              f"Checks: {', '.join(checks)}.")
    report += "\n\nElapsed by group (overlapping): " + ", ".join(
        f"{name} {timings[name] // 60}m {timings[name] % 60}s" for name in groups)
    if base:
        report += f"\n\nBase `{base}`. Focused checks only. Full coverage thresholds were not measured."
        if methods:
            report += "\n\nXCTest methods passed\n" + "".join(f"\n- `{m}`" for m in methods)
    return report + (f"\n\n```text\n{signed}\n```" if signed else "\n\nLocal result, unsigned.")


def validate(body, head, tree, base, plan):
    body = body.replace("\r\n", "\n")
    if (body.count(MAC_BEGIN) != 1 or body.count(MAC_END) != 1
            or len(re.findall(rf"^{HEADING}[ \t]*$", body, re.M)) != 1):
        raise ValueError("Expected a single generated native Mac report")
    section = re.search(rf"^{MAC_BEGIN}\n(.*?)\n{MAC_END}$", body, re.M | re.S)
    if not section:
        raise ValueError("Expected the opening and closing markers on their own lines")
    block = section[1]
    if not plan[0] and block == no_changes(base, head):
        return
    # Only timing, tool versions and an optional full-suite receipt vary.
    # Rebuild the whole section so text elsewhere in the body cannot satisfy it.
    summary = re.search(r"^Passed \d+ (full|affected) stages in (\d+)m ([0-5]?\d)s "
                        r"on macOS ([\d.]+) \(arm64\) with (Xcode [^\r\n]+)\.$", block, re.M)
    if not summary:
        raise ValueError("Missing native results for this revision")
    full = summary[1] == "full"
    groups, methods = (MAC_LANES, []) if full else plan
    timings = {name: int(minutes) * 60 + int(seconds)
               for name, minutes, seconds in re.findall(r"\b(\w+) (\d+)m ([0-5]?\d)s", block)}
    if not groups or not set(groups) <= timings.keys():
        raise ValueError("Missing native checks for this comparison")
    receipt = re.search(r"^mx-mac-v1 [A-Za-z0-9+/=]+ [A-Za-z0-9+/=]+$", block, re.M) if full else None
    expected = render(head, tree, None if full else base, groups, methods,
                      int(summary[2]) * 60 + int(summary[3]),
                      dict(macos=summary[4], arch="arm64", xcode=summary[5]), timings,
                      receipt[0] if receipt else None)
    if block != expected:
        raise ValueError("Native results are outdated or incomplete")


if __name__ == "__main__":
    pr = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())["pull_request"]
    base, head = pr["base"]["sha"], pr["head"]["sha"]
    if git("rev-parse", "HEAD") != head:
        raise SystemExit("Check out the PR head before checking its native report")
    try:
        validate(pr["body"] or "", head, git("rev-parse", "HEAD^{tree}"), base, impact(base))
    except ValueError as error:
        raise SystemExit(f"{error}. Run ./ci/mac-evidence --disposable-mac --pr NUMBER for this commit.")
    print("Native report matches this PR revision.")
