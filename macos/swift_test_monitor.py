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


def progress(line):
    try:
        record = json.loads(line)
    except (ValueError, UnicodeError):
        return None
    if not isinstance(record, dict) or record.get("kind") != "event":
        return None
    payload = record.get("payload")
    if not isinstance(payload, dict):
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


def result_status(command, status, current):
    # A GUI fixture can end the helper with status 0 before Swift Testing
    # flushes xUnit. Attribute that failure here, before an export is tried.
    # The coverage step still checks the exact discovered inventory.
    if status or "--xunit-output" not in command:
        return status
    path = command[command.index("--xunit-output") + 1]
    try:
        if ET.parse(path).find(".//testcase") is not None:
            return 0
    except (OSError, ET.ParseError):
        pass
    print(f"::error::SwiftPM exited without complete xUnit output. Last test event was {current}.", flush=True)
    return 1


def run(command, stall=120):
    with tempfile.TemporaryDirectory(prefix="mx-swift-", dir="/tmp") as scratch:
        directory = Path(scratch).resolve()
        events = directory / "events.jsonl"
        offsets = {}
        current = "Swift Testing startup"
        deadline = None
        probe_at = time.monotonic()
        process = subprocess.Popen([*command, "--event-stream-output-path", events],
                                   env=dict(os.environ, TMPDIR=str(directory) + "/"))
        try:
            while True:
                for name in updates(directory, offsets):
                    current = name
                    deadline = time.monotonic() + stall
                    print("SwiftPM:", name, flush=True)
                if process.poll() is not None:
                    return result_status(command, process.returncode, current)
                if deadline is None and time.monotonic() >= probe_at:
                    # Allow the normal job budget for compilation. Also
                    # catch a helper blocked before emitting its first event.
                    probe_at = time.monotonic() + 5
                    if next(helpers(process.pid), None):
                        deadline = time.monotonic() + stall
                if deadline is not None and time.monotonic() >= deadline:
                    print(f"::error::SwiftPM stalled during {current}", flush=True)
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
    sys.exit(run(sys.argv[1:]))
