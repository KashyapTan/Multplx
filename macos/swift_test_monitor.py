"""CI-only SwiftPM progress. Never print test inputs, attachments or raw process samples."""
import json
import os
import signal
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET


def event(line):
    try:
        record = json.loads(line)
    except (ValueError, UnicodeError):
        return None
    if not isinstance(record, dict) or record.get("kind") != "event":
        return None
    payload = record.get("payload")
    return payload if isinstance(payload, dict) else None


def progress(line):
    payload = event(line)
    if payload is None:
        return None
    if payload.get("kind") == "runStarted":
        return "Swift Testing started"
    if payload.get("kind") != "testStarted":
        return None
    # Swift Testing puts arguments and display text in other fields. Keep
    # only the source identifier preceding the first parenthesis.
    identifier = str(payload.get("testID", "")).split("(", 1)[0]
    if re.fullmatch(r"(?:MultplxTests|HostBridgeTests)(?:[./][a-zA-Z0-9_]+)+", identifier):
        return identifier
    return "Swift test"


def updates(directory, offsets):
    # SwiftPM 6.3 writes directly. 6.4 merges per-target files only at exit.
    streams = sorted(directory.glob("swiftpm-test-output-*/event-stream-*.jsonl"))
    merged = directory / "events.jsonl"
    if not streams and not any(path != merged for path in offsets):
        streams = [merged]
    for path in streams:
        try:
            with path.open("rb") as stream:
                stream.seek(offsets.get(path, 0))
                while (line := stream.readline()).endswith(b"\n"):
                    offsets[path] = stream.tell()
                    if name := progress(line):
                        yield name
        except FileNotFoundError:
            continue  # The target may have finished and removed its scratch file.


def helpers(parent):
    # Restrict diagnostics to SwiftPM's direct test helpers, never a name
    # search across the desktop or a worker from another build.
    children = subprocess.run(["/usr/bin/pgrep", "-P", str(parent)], capture_output=True, timeout=3)
    for child in children.stdout.split():
        if not child.isdigit():
            continue
        result = subprocess.run(["/bin/ps", "-p", child, "-o", "ppid=,comm="],
                                capture_output=True, text=True, timeout=3)
        fields = result.stdout.strip().split(maxsplit=1)
        if (len(fields) == 2 and fields[0] == str(parent)
                and Path(fields[1]).name in ("swiftpm-testing-helper", "swiftpm-testing")):
            yield int(child)


def diagnose(parent, directory):
    markers = ("trackMouse:", "mouseDown:", "nextEventMatchingMask:", "runModal",
               "waitUntilExit", "semaphore_wait_trap", "HostedView.click", "swift_task_switch")
    for child in helpers(parent):
        sample = directory / "sample"
        subprocess.run(["/usr/bin/sample", str(child), "1", "-file", str(sample)],
                       timeout=6, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if sample.exists():
            trace = sample.read_text(errors="ignore")
            print("SwiftPM sample markers:", [m for m in markers if m in trace], flush=True)
            sample.unlink()


def issue_annotation(issue, locations=None):
    # Older Swift Testing streams omit severity and isFailure.
    if (not isinstance(issue, dict) or issue.get("isKnown") is not False
            or issue.get("isFailure", True) is not True or issue.get("severity", "error") != "error"):
        return None
    location = issue.get("sourceLocation")
    if not isinstance(location, dict):
        return None
    position = source_position(location.get("fileID"), location.get("line"), location.get("column"))
    if not position:
        return None
    if locations is not None:
        locations.add(position)
    file_id, line, column = position
    return f"::error file=macos/Tests/{file_id},line={line},col={column}::SwiftPM test issue"


def source_position(file_id, line, column):
    if type(line) is not int or type(column) is not int or min(line, column) < 1:
        return None
    # Match a compiler file ID to the checkout. Never open or print an event path.
    tests = Path(__file__).parent / "Tests"
    if tests.is_symlink():
        return None
    for target in ("MultplxTests", "HostBridgeTests", "PowerLeaseTests"):
        folder = tests / target
        if folder.is_symlink():
            continue
        for source in folder.glob("*.swift"):
            if (file_id != f"{target}/{source.name}"
                    or not re.fullmatch(r"[A-Za-z0-9_]+\.swift", source.name)
                    or source.is_symlink() or not source.is_file()):
                continue
            lines = source.read_bytes().splitlines()
            if line <= len(lines) and column <= len(lines[line - 1]) + 1:
                return f"{target}/{source.name}", line, column
    return None


def failure_summary(directory, status, report, cases, command=()):
    # Re-read the final stream on failure only. Never include event text,
    # runtime paths, test identifiers, error messages or caller-supplied labels.
    annotations, locations = set(), set()
    counts = dict(runStarted=0, runEnded=0, testStarted=0, testEnded=0, issueRecorded=0)
    merged = directory / "events.jsonl"
    streams = [merged] if merged.is_file() else directory.glob("swiftpm-test-output-*/event-stream-*.jsonl")
    for path in streams:
        try:
            with path.open("rb") as stream:
                for line in stream:
                    payload = event(line) or {}
                    kind = payload.get("kind")
                    if isinstance(kind, str) and kind in counts:
                        counts[kind] += 1
                    if kind == "issueRecorded" and len(annotations) < 8:
                        try:
                            if annotation := issue_annotation(payload.get("issue"), locations):
                                annotations.add(annotation)
                        except Exception:
                            continue  # Optional locations must never replace the failure summary.
        except OSError:
            continue  # SwiftPM can remove per-target streams as it exits.
    fields = " ".join(f"{key}={value}" for key, value in counts.items())
    print(f"::error::SwiftPM status={status} xunit={report} cases={cases} {fields}", flush=True)
    for annotation in sorted(annotations):
        print(annotation, flush=True)
    # The event streams disappear before the failure-only upload step.
    # Leave only checked coordinates alongside the CI report.
    runner = Path(os.environ.get("RUNNER_TEMP", ""))
    if (locations and os.environ.get("GITHUB_ACTIONS") == "true" and runner.is_absolute()
            and "--xunit-output" in command[:-1]
            and Path(command[command.index("--xunit-output") + 1]) == runner / "swift.xml"):
        try:
            with (runner / "swiftpm-locations.json").open("x") as output:
                json.dump(sorted(locations), output)
        except OSError:
            pass  # Optional diagnostics must not affect the test result.


def failure_locations(directory):
    # Treat the runner-local handoff as untrusted. Rebuild each ID from
    # checkout sources again rather than forwarding any supplied string.
    path = directory / "swiftpm-locations.json"
    try:
        if path.is_symlink() or not path.is_file():
            return []
        with path.open("rb") as source:
            data = source.read(4097)
        if len(data) > 4096:
            return []
        rows = json.loads(data)
        if not isinstance(rows, list) or len(rows) > 8:
            return []
        return sorted({position for row in rows if isinstance(row, list) and len(row) == 3
                       if (position := source_position(*row))})
    except (OSError, ValueError, RecursionError):
        return []


def xunit_cases(path):
    try:
        root = ET.parse(path)
    except OSError:
        return "unavailable", []
    except (ET.ParseError, ValueError, LookupError):
        return "malformed", []
    cases = root.findall(".//testcase")
    if not cases or any(not case.get("name") or not case.get("classname") for case in cases):
        return "incomplete", cases
    if any(root.find(f".//{tag}") is not None for tag in ("failure", "error", "skipped")):
        return "failed", cases
    return "reported", cases


def xunit_status(path):
    report, cases = xunit_cases(path)
    return report, len(cases)


def failure_artifact(directory):
    # This file leaves the runner before XCTest finishes. Only include
    # counts, source methods and checked positions, never runtime labels.
    report, cases = xunit_cases(directory / "swift.xml")
    failed = [case for case in cases if case.find("failure") is not None or case.find("error") is not None]
    methods = {}
    labels = set()
    for case in failed:
        suite = case.get("classname", "")
        method = case.get("name", "").partition("(")[0]
        if (not re.fullmatch(r"(?:MultplxTests|HostBridgeTests)(?:\.[A-Za-z_][A-Za-z0-9_]*)*", suite)
                or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]{0,127}", method)):
            continue
        module = suite.partition(".")[0]
        if module not in methods:
            folder = Path(__file__).parent / "Tests" / module
            methods[module] = {name for source in folder.rglob("*.swift") if not source.is_symlink()
                               for name in re.findall(r"\bfunc\s+([A-Za-z_]\w*)\s*\(", source.read_text())}
        if method in methods[module]:
            labels.add(f"{module}.{method}")
        if len(labels) == 10:
            break
    summary = {"xunit": report, "cases": len(cases), "failed": len(failed),
               "skipped": sum(case.find("skipped") is not None for case in cases),
               "failed_methods": sorted(labels)}
    positions = []
    for file_id, line, column in failure_locations(directory):
        position = {"file": f"macos/Tests/{file_id}", "line": line, "column": column}
        # Preserve the existing 2 KiB budget even with long source names.
        if len(json.dumps(dict(summary, issue_locations=positions + [position]))) >= 2048:
            break
        positions.append(position)
    if positions:
        summary["issue_locations"] = positions
    with (directory / "swiftpm-failure.json").open("x") as output:
        json.dump(summary, output)


def result_status(command, status, current, directory):
    # A GUI fixture can end the helper with status 0 before Swift Testing
    # flushes xUnit. The coverage step checks the exact discovered inventory.
    if "--xunit-output" not in command:
        return status
    report, cases = xunit_status(command[command.index("--xunit-output") + 1])
    if status or report != "reported":
        failure_summary(directory, status, report, cases, command)
        if not status:
            print(f"SwiftPM exited without complete passing xUnit output. Last test event was {current}.", flush=True)
        return status or 1
    return 0


def test_environment(command, directory):
    env = dict(os.environ, TMPDIR=str(directory) + "/")
    env.pop("MULTPLX_SWIFTPM_TEST_LOOP", None)
    required = {"--xunit-output", "--disable-xctest", "--enable-swift-testing"}
    if required.issubset(command) and "list" not in command and "--list-tests" not in command:
        env["MULTPLX_SWIFTPM_TEST_LOOP"] = "1"
    return env


def run(command, stall=120):
    with tempfile.TemporaryDirectory(prefix="mx-swift-", dir="/tmp") as scratch:
        directory = Path(scratch).resolve()
        events = directory / "events.jsonl"
        offsets = {}
        current = "Swift Testing startup"
        deadline = None
        probe_at = time.monotonic()
        process = subprocess.Popen([*command, "--event-stream-output-path", events],
                                   env=test_environment(command, directory))
        try:
            while True:
                for name in updates(directory, offsets):
                    current = name
                    deadline = time.monotonic() + stall
                    print("SwiftPM:", name, flush=True)
                if process.poll() is not None:
                    return result_status(command, process.returncode, current, directory)
                if deadline is None and time.monotonic() >= probe_at:
                    # Allow the normal job budget for compilation. Also
                    # catch a helper blocked before emitting its first event.
                    probe_at = time.monotonic() + 5
                    if next(helpers(process.pid), None):
                        deadline = time.monotonic() + stall
                if deadline is not None and time.monotonic() >= deadline:
                    failure_summary(directory, "stalled", "pending", 0, command)
                    print(f"SwiftPM stalled during {current}", flush=True)
                    try:
                        diagnose(process.pid, directory)
                    except (OSError, subprocess.TimeoutExpired):
                        print("SwiftPM helper sample unavailable", flush=True)
                    return 1
                time.sleep(0.5)
        finally:
            if process.poll() is None:
                # SwiftPM puts the helper in a separate process group.
                # Recheck parentage and executable before stopping it.
                try:
                    for child in helpers(process.pid):
                        os.kill(child, signal.SIGTERM)
                except (OSError, subprocess.TimeoutExpired):
                    pass
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()


if __name__ == "__main__":
    if sys.argv[1:] == ["--failure-artifact"]:
        failure_artifact(Path(os.environ["RUNNER_TEMP"]))
    else:
        sys.exit(run(sys.argv[1:]))
