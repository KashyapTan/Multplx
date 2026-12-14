"""Require exact, disjoint coverage of native XCTest methods in both CI runs."""
from collections import Counter
import json
from pathlib import Path
import re
import sys


def cases(nodes):
    for node in nodes:
        if node["nodeType"] == "Test Case":
            yield node
        else:
            yield from cases(node.get("children", []))


def inventory(folder):
    # Determine membership by XCTest class, independently of the project file
    # and Xcode discovery. Names are globally unique to avoid ambiguous reports.
    suites = {"chat": [], "workspace": []}
    owners = {"ChatUITests": "chat", "MultplxUITests": "workspace"}
    for source in sorted(folder.rglob("*.swift")):
        owner = None
        text = source.read_text()
        for match in re.finditer(r"\b(?:class|extension)\s+(\w+)|\bfunc\s+(test\w+)\s*\(\s*\)", text):
            if match[1]:
                owner = match[1]
            elif owner not in owners:
                raise ValueError(f"Unassigned test in {source.name}: {match[2]}")
            else:
                suites[owners[owner]].append(match[2] + "()")
        if re.search(r"\bXCTSkip(?:If|Unless)?\b", text):
            raise ValueError(f"Unexpected XCTest skip in {source.name}")
    names = suites["chat"] + suites["workspace"]
    if not all(suites.values()) or len(set(names)) != len(names):
        raise ValueError("Expected two nonempty suites with unique test names")
    return suites


def verify(suite, expected, nodes):
    observed = list(cases(nodes))
    passed = [test["name"] for test in observed if test["result"] == "Passed"]
    missing = Counter(expected) - Counter(passed)
    extra = Counter(passed) - Counter(expected)
    if not expected or len(observed) != len(passed) or missing or extra:
        raise ValueError(f"{suite} expected {len(expected)}, ran {len(observed)}, passed {len(passed)}. "
                         f"Missing or unsuccessful: {sorted(missing.elements())}. "
                         f"Unexpected or duplicate: {sorted(extra.elements())}.")
    return f"Verified all {len(passed)} {suite} UI tests"


def main(args):
    suites = inventory(Path(__file__).with_name("UITests"))
    if args == ["--inventory"]:
        for suite, names in suites.items():
            print(f"{suite} ({len(names)} tests): " + ", ".join(sorted(names)))
        return
    suites["all"] = suites["workspace"] + suites["chat"]
    suites["smoke"] = ["testPackagedRuntimeOpensChatAndWorkspace()"]
    if len(args) != 2 or args[0] not in suites:
        sys.exit("Expected --inventory or {workspace|chat|all|smoke} report.json")
    suite, report = args
    print(verify(suite, suites[suite], json.loads(Path(report).read_text())["testNodes"]))


if __name__ == "__main__":
    main(sys.argv[1:])
