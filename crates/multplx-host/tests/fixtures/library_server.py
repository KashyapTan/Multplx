"""Read-only stdio server for disposable private-host integration tests."""
import json
import sys
from pathlib import Path


# A distinct source file per server. The filename and sibling value are
# never given to the synthetic providers. Record every start, even on EOF.
script = Path(__file__)
value = script.with_suffix(".value").read_text()


def record(event):
    with script.with_name("server-events").open("a") as events:
        print(script.stem, event, file=events)


record("start")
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
    else:
        assert ready and method == "tools/call"
        assert request["params"]["name"] == "lookup"
        key = request["params"]["arguments"]["key"]
        record("call " + key)
        result = {"content": [{"type": "text", "text": value + "/" + key}], "isError": False}
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
