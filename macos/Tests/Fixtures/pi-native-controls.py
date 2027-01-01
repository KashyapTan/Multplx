#!/usr/bin/env python3
"""Exercise the actual Pi CLI and the native Mac controls without inference."""

import hashlib
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import uuid


def wait_for(message, condition):
    until = time.monotonic() + 12
    while time.monotonic() < until:
        result = condition()
        if result:
            return result
        time.sleep(0.05)
    raise AssertionError(message)


def main():
    extension = Path(os.environ.get("MX_MAC_PI_FIXTURE_EXTENSION",
                                    Path(__file__).resolve().parents[3] / "cli/Runtime/.pi/extensions/mx-native-chat.ts"))
    legacy = os.environ.get("MX_MAC_PI_LEGACY_FIXTURE") == "1"
    requests = []
    with_mcp = os.environ.get("MX_MAC_PI_MCP_FIXTURE") == "1"

    class LoopbackModel(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            assert self.path == "/v1/chat/completions", self.path
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            requests.append(request["model"])
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            for delta, finish_reason in [({"role": "assistant", "content": "MX_PI_LOOPBACK_REPLY"}, None), ({}, "stop")]:
                chunk = {"id": "fixture-reply", "model": request["model"], "object": "chat.completion.chunk",
                         "choices": [{"index": 0, "delta": delta, "finish_reason": finish_reason}]}
                self.wfile.write(("data: " + json.dumps(chunk) + "\n\n").encode())
            self.wfile.write(b"data: [DONE]\n\n")

    with tempfile.TemporaryDirectory(prefix="mxpi-fixture-", dir="/tmp") as spelling, \
            ThreadingHTTPServer(("127.0.0.1", 0), LoopbackModel) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        home = Path(spelling).resolve()
        state = home / "state"
        state.mkdir()
        extensions = home / ".pi" / "extensions"
        extensions.mkdir(parents=True)
        shutil.copyfile(extension, extensions / extension.name)
        prompts = home / "prompts"
        prompts.mkdir()
        (prompts / "fixture-command.md").write_text("---\ndescription: Fixture command\n---\nFixture prompt\n")
        (home / "models.json").write_text(json.dumps({"providers": {"fixture": {
            "baseUrl": f"http://127.0.0.1:{server.server_port}/v1", "api": "openai-completions", "apiKey": "fixture-key",
            "models": [{"id": "one", "name": "Fixture One", "reasoning": True},
                       {"id": "two", "name": "Fixture Two", "reasoning": True}],
        }}}))
        env = {"PATH": os.environ["PATH"], "HOME": str(home), "TERM": "xterm-256color", "PI_CODING_AGENT_DIR": str(home),
               "PI_OFFLINE": "1", "MX_HOME": str(home)}
        if with_mcp:
            fixture = Path(__file__).resolve().with_name("mcp-stdio.py")
            (home / "mcp.json").write_text(json.dumps({"mcpServers": {"docs": {
                "command": sys.executable, "args": [str(fixture)], "exposure": "direct"
            }}}))
        socket = str(home / "tmux.sock")

        def tmux(*args):
            return subprocess.check_output(["tmux", "-S", socket, *args], env=env, text=True, timeout=8)

        def start(*args):
            shell = 'printf "%s\\n" "$$" > "$MX_HOME/state/.lock"; exec pi "$@"'
            mode = [] if legacy or with_mcp else ["--no-mcp"]
            tmux("new-session", "-d", "-s", "fixture", "-x", "100", "-y", "30", "-c", str(home),
                 "/bin/sh", "-c", shell, "pi-fixture", *mode, "--offline", "--prompt-template",
                 str(prompts / "fixture-command.md"), *args)
            tmux("set-option", "-s", "exit-empty", "off")

        def launch(*args):
            start("--approve", *args)
            record = wait_for("Pi did not publish a native controls receipt", lambda: next(state.glob(".pi-native-control.*.json"), None))
            return json.loads(record.read_text())

        def invoke(receipt, method, **kwargs):
            assert re.fullmatch(r"/tmp/mxpi-[A-Za-z0-9]{6}/s", receipt["socketPath"])
            request = {"sessionID": receipt["sessionID"], "token": receipt["token"], "method": method, **kwargs}
            result = subprocess.check_output(["/usr/bin/nc", "-U", receipt["socketPath"]],
                                             input=json.dumps(request) + "\n", text=True, timeout=8)
            return json.loads(result)

        def quit_pi():
            tmux("send-keys", "-l", "--", "/quit")
            tmux("send-keys", "Enter")
            wait_for("Pi did not retire its exact socket receipt", lambda: not list(state.glob(".pi-native-control.*.json")))
            wait_for("Pi did not exit its fixture terminal", lambda: subprocess.run(
                ["tmux", "-S", socket, "has-session", "-t", "=fixture"], env=env,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=8).returncode == 1)

        try:
            if legacy:
                start("--approve", "--model", "fixture/one")
                wait_for("Pi did not load the trusted project extension", lambda: extension.name in tmux("capture-pane", "-p"))
                assert not list(state.glob(".pi-native-control.*.json")), "Legacy Pi published unsupported native controls"
                quit_pi()
                print("Pi 0.81.1 loaded the native-control extension and kept its terminal controls available.")
                return
            start("--no-approve", "--model", "fixture/one")
            wait_for("Untrusted Pi fixture failed to start", lambda: "fixture/one" in tmux("capture-pane", "-p")
                     or "one •" in tmux("capture-pane", "-p"))
            assert not list(state.glob(".pi-native-control.*.json")), "Untrusted Pi published native control"
            tmux("kill-session", "-t", "=fixture")
            receipt = launch("--model", "fixture/one")
            assert receipt["home"] == str(home)
            caps = invoke(receipt, "capabilities")["result"]
            assert caps["sessionID"] == receipt["sessionID"]
            if with_mcp:
                wait_for("Pi did not register the fixture MCP server",
                         lambda: invoke(receipt, "mcp")["result"]["mcpTools"] == {"docs": ["fixture_search"]})
                assert "error" in invoke(receipt, "mcp", token="stale-token")
                # Add to this running process using the same ownership envelope as mx mcp.
                def digest(text):
                    return hashlib.sha256(text.encode()).hexdigest()

                profile = home / "mcp.json"
                config = json.loads(profile.read_text())
                entry = {"args": [str(fixture)], "command": sys.executable}
                config["mcpServers"]["extra"] = entry
                profile.write_text(json.dumps(config))
                edit = {"name": "extra", "revision": "a" * 32}
                ownership = {"profile": digest(str(profile)), "digest": digest(json.dumps(entry, separators=(",", ":")))}
                registry = home / ".config/multplx/mcp.json"
                registry.parent.mkdir(exist_ok=True, parents=True)
                registry.write_text(json.dumps({"extra": {"revision": edit["revision"], "transport": "stdio",
                                                           "targets": {"pi": ownership}}}))
                assert not invoke(receipt, "mcp", add=dict(edit, revision="b" * 32))["result"]["accepted"]
                assert invoke(receipt, "mcp", add=edit)["result"]["accepted"]
                wait_for("Live Pi registration did not advertise tools",
                         lambda: invoke(receipt, "mcp")["result"]["mcpTools"].get("extra") == ["fixture_search"])
                assert not invoke(receipt, "mcp", remove=edit)["result"]["accepted"]
                del config["mcpServers"]["extra"]
                profile.write_text(json.dumps(config))
                registry.write_text("{}")
                assert invoke(receipt, "mcp", remove=edit)["result"]["accepted"]
                wait_for("Removed tools remained visible in Pi",
                         lambda: invoke(receipt, "mcp")["result"]["mcpTools"] == {"docs": ["fixture_search"]})
                quit_pi()
                print("Pi MCP tool registration verified using an isolated stdio server.")
                return
            assert "fixture-command" in {item["name"] for item in caps["commands"]}
            assert {item["id"] for item in caps["models"]} == {"fixture/one", "fixture/two"}
            assert caps["model"] == "fixture/one" and "high" in caps["efforts"]
            assert "error" in invoke(receipt, "capabilities", token="stale-token")
            assert "error" in invoke(receipt, "model", id="fixture/two", expectedModel="stale", expectedEffort=caps["effort"])
            change = invoke(receipt, "model", id="fixture/two", expectedModel=caps["model"], expectedEffort=caps["effort"])
            assert change["result"]["model"] == "fixture/two", change
            caps = invoke(receipt, "capabilities")["result"]
            change = invoke(receipt, "effort", id="high", expectedModel=caps["model"], expectedEffort=caps["effort"])
            assert change["result"]["effort"] == "high", change
            current = invoke(receipt, "capabilities")["result"]
            assert current["effort"] == "high" and current["model"] == "fixture/two"
            assert receipt["supportsSend"]
            first = invoke(receipt, "activity")["result"]
            request = dict(requestID=str(uuid.uuid4()), text="Invoice fixture\nOpen the attachment using its local path.",
                           leafID=first.get("leafID"))
            assert "error" in invoke(receipt, "send", **dict(request, text="/model"))
            assert "error" in invoke(receipt, "send", **dict(request, leafID="stale"))
            assert "error" in invoke(receipt, "send", token="stale", **request)
            tmux("send-keys", "-l", "--", "draft")
            wait_for("Pi did not render the draft", lambda: "draft" in tmux("capture-pane", "-p"))
            assert "error" in invoke(receipt, "send", **request)
            tmux("send-keys", "C-u")
            wait_for("Pi did not clear the draft", lambda: "draft" not in tmux("capture-pane", "-p"))
            result = invoke(receipt, "send", **request)
            assert result["result"]["submitted"] == request["requestID"], result
            assert "error" in invoke(receipt, "send", **request)
            wait_for("Pi did not receive the local model response", lambda: "MX_PI_LOOPBACK_REPLY" in tmux("capture-pane", "-p"))
            assert requests == ["two"], requests
            session = wait_for("Pi did not save the fixture conversation", lambda: next((home / "sessions").rglob("*.jsonl"), None))
            activity = invoke(receipt, "activity")["result"]
            assert activity["sessionID"] == receipt["sessionID"] and activity["leafID"]
            assert activity["model"] == "fixture/two" and activity["effort"] == "high" and activity["contextWindow"] > 0
            assert Path(activity["transcriptPath"]).samefile(session)
            quit_pi()
            continued = launch("--session", str(session))
            assert continued["sessionID"] == receipt["sessionID"] and continued["token"] != receipt["token"]
            assert "error" in invoke(continued, "capabilities", token=receipt["token"])
            assert invoke(continued, "activity")["result"] == activity
            resumed = invoke(continued, "capabilities")["result"]
            assert resumed["model"] == current["model"] and resumed["effort"] == current["effort"]
            wait_for("Pi did not restore the CLI history", lambda: "MX_PI_LOOPBACK_REPLY" in tmux("capture-pane", "-p"))
            assert requests == ["two"], requests
            quit_pi()
            print("Pi native message confirmation, commands, model, thinking, context and exact session resume verified against one loopback model turn.")
        finally:
            subprocess.run(["tmux", "-S", socket, "kill-server"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=8)
            server.shutdown()


if __name__ == "__main__":
    main()
