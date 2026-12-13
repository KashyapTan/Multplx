"""Opt-in offline check against an installed Codex app server, without a model turn."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile


def verify(home, process):
    def rpc(method, **params):
        request = {"method": method, "params": params}
        if method != "initialized":
            request["id"] = 1
        print(json.dumps(request), file=process.stdin, flush=True)
        if method == "initialized":
            return
        while True:
            message = json.loads(process.stdout.readline())
            if message.get("id") == 1:
                assert "error" not in message, message
                return message["result"]

    info = rpc("initialize", clientInfo={"name": "multplx-macos", "version": "1.0"}, capabilities={"experimentalApi": True})
    print(info["userAgent"])
    rpc("initialized")
    thread = rpc("thread/start", cwd=str(home), ephemeral=True)["thread"]["id"]

    def inventory():
        return rpc("mcpServerStatus/list", threadId=thread, detail="toolsAndAuthOnly", limit=20)["data"]

    assert not inventory()
    server = Path(__file__).resolve().with_name("mcp-stdio.py")
    config = home / "config.toml"
    config.write_text(f'[features]\napps=false\n[mcp_servers.fixture]\ncommand="{sys.executable}"\nargs=["{server}", "{home}/starts"]\n')
    rpc("config/mcpServer/reload")
    starts = []
    for _ in range(3):
        rows = inventory()
        starts.append(len((home / "starts").read_text().splitlines()))
        assert len(rows) == 1 and rows[0]["name"] == "fixture"
        assert rows[0]["runtimeStatus"] == "connected"
        assert "fixture_search" in [tool["name"] for tool in rows[0]["tools"].values()]
    print("Server starts after three inventories:", starts)
    assert starts[-1] == starts[-2], starts
    config.write_text("[features]\napps=false\n")
    rpc("config/mcpServer/reload")
    assert not inventory()


if __name__ == "__main__":
    signal.alarm(40)
    with tempfile.TemporaryDirectory() as spelling:
        root = Path(spelling).resolve()
        (root / "config.toml").write_text("[features]\napps=false\n")
        env = {"HOME": str(root), "CODEX_HOME": str(root), "PATH": os.environ["PATH"]}
        with subprocess.Popen(["codex", "app-server", "--listen", "stdio://"], env=env, cwd=root,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True) as child:
            try:
                verify(root, child)
            finally:
                child.stdin.close()
                child.wait(timeout=10)
    print("Verified thread-scoped MCP discovery, reload and removal.")
