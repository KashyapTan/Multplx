"""Read-only stdio server for disposable private-host integration tests."""
import base64
import fcntl
import json
import os
import sys
import time
from pathlib import Path


# A distinct source file per server. The filename and sibling value are
# never given to the synthetic providers. Record every start, even on EOF.
script = Path(__file__)
value = script.with_suffix(".value").read_text()


def record(event):
    with script.with_name("server-events").open("a") as events:
        print(script.stem, event, file=events)


record("start")
# Lifecycle tests observe process ownership without trusting PIDs. The OS
# releases the shared lock on every exit path, including an abrupt crash.
if script.with_suffix(".lock").exists():
    live = script.with_suffix(".lock").open()
    fcntl.flock(live, fcntl.LOCK_SH)
    if script.with_suffix(".requires").exists():
        assert os.environ["LAB_SERVICE_TOKEN"] == "fixture-" + value
# Only the matrix wrappers supply these arguments. Reaching initialize
# proves the approved launcher, argument order, bindings and cwd survived.
if script.with_suffix(".matrix").exists():
    source = script.stem.split("-")[1]
    assert sys.argv[1:] == ["via-" + source, "--mode=readonly", "@maps/" + source]
    assert os.environ["LAB_COLOR"] == {"codex": "teal", "claude": "bronze", "cursor": "ochre"}[source]
    if source == "codex":
        assert os.environ["LAB_KEY"] == "entry-" + value
    else:
        assert "LAB_KEY" not in os.environ
    if source == "cursor":
        assert Path.cwd() == script.parent / "working folder"

ready = False
for line in sys.stdin:
    request = json.loads(line)
    assert request["jsonrpc"] == "2.0"
    method = request["method"]
    if method == "initialize":
        result = {
            "protocolVersion": request["params"]["protocolVersion"],
            "capabilities": {"tools": {}},
            "serverInfo": {"name": script.stem, "version": "1.0"},
        }
    elif method == "notifications/initialized":
        ready = True
        continue
    elif method == "tools/list":
        assert ready
        record("list")
        pause = script.with_suffix(".pause")
        if pause.exists():
            marker = script.with_suffix(".listed")
            if marker.exists():
                script.with_suffix(".waiting").touch()
                deadline = time.monotonic() + 12
                while pause.exists():
                    assert time.monotonic() < deadline
                    time.sleep(0.01)
            marker.touch()
        result = {"tools": [{
            "name": "lookup",
            "description": "Read a fixture entry",
            "inputSchema": {
                "type": "object",
                "properties": {"key": {"type": "string"}},
                "required": ["key"],
                "additionalProperties": False,
            },
        }]}
        if script.with_suffix(".large").exists():
            start = int(request["params"].get("cursor", "0"))
            if start < 1000:
                result = {
                    "tools": [
                        {**result["tools"][0], "name": f"entry_{n}", "description": "Read " * 48}
                        for n in range(start, start + 100)
                    ],
                    "nextCursor": str(start + 100),
                }
        if script.with_suffix(".matrix").exists():
            result["tools"].append({**result["tools"][0], "name": "erase"})
    else:
        assert ready and method == "tools/call"
        assert request["params"]["name"] == "lookup"
        key = request["params"]["arguments"]["key"]
        record("call " + key)
        crash = script.with_suffix(".crash")
        if crash.exists():
            crash.unlink()
            os._exit(23)  # Call observed, reply lost. Never retry implicitly.
        result = {"content": [{"type": "text", "text": value + "/" + key}], "isError": False}
        image = script.with_suffix(".image")
        if image.exists():
            assert key == "sample"
            result["content"].append({
                "type": "image", "mimeType": "image/png",
                "data": base64.b64encode(image.read_bytes()).decode("ascii"),
            })
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
