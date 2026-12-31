"""Require exact, disjoint coverage of native XCTest methods in all CI runs."""
from collections import Counter
import json
import os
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


def shards(suites):
    # Rounded XCTest seconds from run 52787808806. Use the median for new cases.
    # The second desktop starts later while the first wave occupies Mac slots.
    seconds = json.loads(Path(__file__).with_name("ui-seconds.json").read_text())
    typical = sorted(seconds.values())[len(seconds) // 2]
    costs = {name: seconds.get(name, typical) for name in suites["workspace"]}
    parts = {"workspace-1": [], "workspace-2": [], "chat": suites["chat"]}
    delay = 0 if not os.environ.get("GITHUB_ACTIONS") else min(600, sum(costs.values()) // 4)
    loads = {"workspace-1": 0, "workspace-2": delay}
    for name in sorted(costs, key=lambda item: (-costs[item], item)):
        target = min(loads, key=loads.get)
        parts[target].append(name)
        loads[target] += costs[name]
    if not all(parts.values()) or Counter(name for part in parts.values() for name in part) != Counter(
            suites["workspace"] + suites["chat"]):
        raise ValueError("Expected a complete partition with no empty XCTest shards")
    return parts


def selectors(parts, suite):
    # Use complementary filters, so unexpected Xcode-discovered tests run
    # and fail the exact results check instead of escaping both shards.
    option = "only" if suite == "workspace-1" else "skip"
    if option == "skip":
        yield "-skip-testing:MultplxUITests/ChatUITests"
    for name in parts["workspace-1"]:
        yield f"-{option}-testing:MultplxUITests/MultplxUITests/{name[:-2]}"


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
    parts = shards(suites)
    if len(args) == 2 and args[0] == "--selectors" and args[1] in ("workspace-1", "workspace-2"):
        print(*selectors(parts, args[1]), sep="\n")
        return
    if args == ["--inventory"]:
        for suite, names in parts.items():
            print(f"{suite} ({len(names)} tests): " + ", ".join(sorted(names)))
        return
    if args and args[0] in ("--selected", "--check-selected"):
        names = [name + "()" for name in args[1].split(",")]
        owners = {name: ("ChatUITests" if suite == "chat" else "MultplxUITests")
                  for suite, methods in suites.items() for name in methods}
        if not names or len(set(names)) != len(names) or not set(names) <= owners.keys():
            raise ValueError("Expected unique, known UI test methods")
        if args[0] == "--selected":
            for name in names:
                print(f"-only-testing:MultplxUITests/{owners[name]}/{name[:-2]}")
        else:
            print(verify("selected", names, json.loads(Path(args[2]).read_text())["testNodes"]))
        return
    suites.update(parts)
    suites["all"] = suites["workspace"] + suites["chat"]
    suites["smoke"] = ["testPackagedRuntimeOpensChatAndWorkspace()"]
    if len(args) != 2 or args[0] not in suites:
        sys.exit("Expected --inventory or {workspace|workspace-1|workspace-2|chat|all|smoke} report.json")
    suite, report = args
    print(verify(suite, suites[suite], json.loads(Path(report).read_text())["testNodes"]))


if __name__ == "__main__":
    main(sys.argv[1:])
