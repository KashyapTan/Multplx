"""Fail CI when the Xcode scheme or suite filter misses a native UI test."""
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


suite, report = sys.argv[1:]
if suite not in {"workspace", "chat"}:
    sys.exit("Expected a workspace or chat suite")
# Check against source, independently of pbxproj membership and XCTest discovery.
expected = []
for source in Path(__file__).with_name("UITests").rglob("*.swift"):
    is_chat = source.name in {"ComposerUITests.swift", "ChatPresentationUITests.swift"}
    if is_chat == (suite == "chat"):
        expected += re.findall(r"\bfunc\s+(test\w+\(\))", source.read_text())

observed = list(cases(json.loads(Path(report).read_text())["testNodes"]))
passed = [test["name"] for test in observed if test["result"] == "Passed"]
if not expected or len(observed) != len(passed) or sorted(expected) != sorted(passed):
    sys.exit(f"{suite} expected {len(expected)} tests, ran {len(observed)}, passed {len(passed)}. "
             f"Missing or unsuccessful: {sorted(set(expected) - set(passed))}. "
             f"Unexpected: {sorted(set(passed) - set(expected))}.")
print(f"Verified all {len(passed)} {suite} UI tests")
