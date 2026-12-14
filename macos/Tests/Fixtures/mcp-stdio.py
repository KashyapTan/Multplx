"""Minimal trusted stdio server for the disposable Codex and Pi checks."""
import json
import os
import sys

if len(sys.argv) > 1:
    with open(sys.argv[1], 'a') as f:
        print(os.getpid(), file=f)
for line in sys.stdin:
    req = json.loads(line)
    if "id" not in req:
        continue
    res = {}
    if req["method"] == "initialize":
        res = {"protocolVersion": req["params"]["protocolVersion"], "capabilities": {"tools": {}},
               "serverInfo": {"name": "fixture", "version": "1.0.0"}}
    if req["method"] == "tools/list":
        res = {"tools": [{"name": "fixture_search", "inputSchema": {"type": "object"}}]}
    print(json.dumps({"id": req["id"], "result": res, "jsonrpc": "2.0"}), flush=True)
