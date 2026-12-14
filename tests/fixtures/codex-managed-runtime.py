#!/usr/bin/env python3
"""Simulated Codex app server for the instrumented launcher and wake test."""

import base64
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import socketserver
import struct
import subprocess
import sys
import tempfile
import threading
import time


THREAD = "123e4567-e89b-12d3-a456-426614174000"
OTHER = "123e4567-e89b-12d3-a456-426614174001"
SUBMISSION = "123e4567-e89b-12d3-a456-426614174002"


def send(stream, value, masked=False):
    content = json.dumps(value).encode()
    length = len(content)
    head = bytes([length]) if length < 126 else b"\x7e" + struct.pack(">H", length)
    if masked:
        head = bytes([head[0] | 128]) + head[1:]
        key = b"test"
        content = key + bytes(byte ^ key[index % 4] for index, byte in enumerate(content))
    stream.write(b"\x81" + head + content)
    stream.flush()


def receive(stream):
    header = stream.read(2)
    if len(header) < 2 or header[0] & 15 == 8:
        return None
    length = header[1] & 127
    if length >= 126:
        length = int.from_bytes(stream.read(2 if length == 126 else 8), "big")
    assert length < 64 * 1024
    key = stream.read(4) if header[1] & 128 else None
    content = stream.read(length)
    if key:
        content = bytes(byte ^ key[index % 4] for index, byte in enumerate(content))
    return json.loads(content)


def upgrade(stream):
    stream.write(
        b"GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
        b"Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
        b"Sec-WebSocket-Version: 13\r\n\r\n"
    )
    stream.flush()
    assert stream.readline().startswith(b"HTTP/1.1 101")
    while stream.readline() != b"\r\n":
        pass


def rpc(stream, method, params, request_id=1):
    send(stream, {"id": request_id, "method": method, "params": params}, masked=True)
    while value := receive(stream):
        if value.get("id") == request_id:
            assert "error" not in value, value
            return value["result"]
    raise AssertionError(f"missing {method} response")


def connect(path):
    client = socket.socket(socket.AF_UNIX)
    client.settimeout(8)
    client.connect(path)
    return client


def proxy(path):
    with connect(path) as client:
        def upload():
            while data := os.read(sys.stdin.fileno(), 4096):
                client.sendall(data)

        threading.Thread(target=upload, daemon=True).start()
        while data := client.recv(4096):
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()


def fake_provider():
    args = sys.argv[1:]
    home = Path(os.environ["CODEX_HOME"])
    if args[0] == "queue":
        if "--help" in args:
            print("--thread --message --remote")
            return
        assert args[args.index("--thread") + 1] == THREAD
        assert "Durable wake" in args[args.index("--message") + 1]
        path = args[args.index("--remote") + 1].removeprefix("unix://")
        with connect(path) as client, client.makefile("rwb") as stream:
            upgrade(stream)
            rpc(stream, "fixture/queue", {})
        print(f"Queued message {SUBMISSION} for thread {THREAD}.")
        return
    if args[0] == "resume":
        assert args[1:2] == ["--remote"] and args[-2:] == [os.environ["MX_ROOT_OVERRIDE"], THREAD]
        return
    index = args.index("app-server")
    if args[index + 1:index + 2] == ["proxy"]:
        proxy(args[args.index("--sock") + 1])
        return
    (home / "app-server-options").write_text(json.dumps(args[:index]))
    control_path = args[index + 2].removeprefix("unix://")
    if (home / "exit-before-socket").exists():
        return
    mx = os.environ["MX_RUST_BIN"]
    cwd = str(Path.cwd())
    thread = {"id": THREAD, "cwd": cwd, "status": {"type": "idle"}}
    loaded = False
    approval_pending = False
    startup_connection = None

    def call_mx(arguments, payload=None):
        return subprocess.run(
            [mx, *arguments], input=json.dumps(payload) if payload else None,
            capture_output=True, text=True, timeout=8, check=True,
        ).stdout

    class Handler(socketserver.StreamRequestHandler):
        def handle(self):
            nonlocal loaded, approval_pending, startup_connection
            approval_capable = False
            headers = {}
            while row := self.rfile.readline().strip():
                if b":" in row:
                    name, value = row.split(b":", 1)
                    headers[name.lower()] = value.strip()
            key = headers[b"sec-websocket-key"]
            token = base64.b64encode(hashlib.sha1(key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest())
            self.wfile.write(
                b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n"
                b"Connection: Upgrade\r\nSec-WebSocket-Accept: " + token + b"\r\n\r\n"
            )
            while value := receive(self.rfile):
                method = value.get("method")
                params = value.get("params", {})
                request = value.get("id")
                if method == "initialize":
                    approval_capable = params.get("capabilities", {}).get("requiredHumanApproval", False)
                    result = {"codexHome": str(home.parent if (home / "other-home").exists() else home)}
                elif method == "initialized":
                    continue
                elif method == "account/read":
                    result = {"account": None, "requiresOpenaiAuth": (home / "requires-login").exists()}
                elif method == "hooks/list":
                    trusted = "untrusted" if (home / "untrusted").exists() else "trusted"
                    result = {"data": [{"cwd": cwd, "hooks": [
                        {"eventName": name, "source": "sessionFlags", "enabled": True,
                         "trustStatus": trusted, "command": script}
                        for name, script in (("sessionStart", "mx-codex-idle.sh"), ("stop", "mx-turnend-guard.sh"))
                    ]}]}
                elif method in ("thread/start", "thread/resume"):
                    if not loaded and approval_capable:
                        expected = (home / "cold-thread-method").read_text()
                        assert method == expected
                        if method == "thread/resume":
                            assert params == {"threadId": THREAD, "excludeTurns": True}
                        else:
                            assert params == {"cwd": cwd}
                        send(self.wfile, {"method": "thread/status/changed", "params": {"threadId": THREAD}})
                        # New and restored live sessions can take longer than
                        # an ordinary control call to initialize.
                        time.sleep(4.25)
                    loaded = True
                    result = {"thread": thread}
                    if approval_pending and approval_capable:
                        send(self.wfile, {"id": request, "result": result})
                        send(self.wfile, {"id": "approval", "method": "item/commandExecution/requestApproval",
                                          "params": {"threadId": THREAD}})
                        continue
                elif method == "thread/read":
                    result = {"thread": thread if params["threadId"] == THREAD else {
                        **thread, "id": OTHER, "cwd": str(home),
                    }}
                elif method == "thread/loaded/list":
                    if not params.get("cursor"):
                        result = {"data": [OTHER], "nextCursor": "second"}
                    else:
                        result = {"data": [THREAD] if loaded else [], "nextCursor": None}
                elif method == "thread/queue/list":
                    result = {"data": []}
                elif method == "turn/start":
                    assert loaded and approval_capable and params["threadId"] == THREAD
                    assert "mx-session-start.sh" in params["input"][0]["text"]
                    approval_pending = True
                    startup_connection = self.wfile
                    send(self.wfile, {"id": request, "result": {"turn": {"id": "startup"}}})
                    assert call_mx(["supervision", "mx-codex-idle.sh", "--register"],
                                   {"session_id": THREAD}).strip() == "{}"
                    send(self.wfile, {"id": "approval", "method": "item/commandExecution/requestApproval",
                                      "params": {"threadId": THREAD}})
                    continue
                elif method == "fixture/approve":
                    assert approval_pending
                    approval_pending = False
                    assert call_mx(["supervision", "mx-codex-idle.sh"], {"session_id": THREAD}).strip() == "{}"
                    send(startup_connection, {"method": "turn/completed", "params": {"turn": {"id": "startup"}}})
                    result = {}
                elif method == "fixture/queue":
                    with (home / "submissions").open("a") as log:
                        log.write(THREAD + "\n")
                    result = {}
                elif method == "fixture/settle":
                    call_mx(["wake", "claim"])
                    for line in call_mx(["wake", "list", "--unfinished"]).splitlines():
                        event = json.loads(line)["event_id"]
                        call_mx(["wake", "disposition", event, "handled", "--detail", "fixture handled"])
                        call_mx(["wake", "ack", event])
                    result = {}
                elif method == "thread/queue/delete":
                    assert params == {"threadId": THREAD, "queuedSubmissionId": SUBMISSION}
                    result = {"deleted": False}
                else:
                    raise AssertionError(method)
                send(self.wfile, {"id": request, "result": result})

    with socketserver.ThreadingUnixStreamServer(control_path, Handler) as server:
        server.daemon_threads = True
        server.serve_forever()


def run_test(binary, repo, resume):
    with tempfile.TemporaryDirectory(prefix="mx-managed-fixture.") as directory:
        lab = Path(directory).resolve()
        root, home, provider, config = (lab / name for name in ("runtime", "home", "provider", "config"))
        for folder in (root / ".agents/skills", root / "bin", root / "share/shell/shims",
                       root / "target/release", home / "state", home / "config", home / "data", home / "projects",
                       config, provider, lab / "bin", lab / "user"):
            folder.mkdir(parents=True, exist_ok=True)
        packaged = root / "target/release/mx"
        launcher = lab / "bin/multplx"
        for exe in (packaged, launcher):
            subprocess.run(["cp", "-p", binary, exe], check=True)
        for path in (root / ".multplx-config", launcher.parent / ".multplx-config"):
            path.write_text(str(config) + "\n")
        (root / ".multplx-release").write_text("0.1.0\n")
        (config / "root").write_text(str(root) + "\n")
        (config / "home").write_text(str(home) + "\n")
        (root / "AGENTS.md").write_text("# Isolated owner\n")
        for script in ("mx-lock.sh", "mx-launcher.sh", "mx-native-observe.sh", "mx-subagent-pretool-check.sh",
                       "mx-codex-idle.sh", "mx-turnend-guard.sh"):
            shutil.copy2(repo / "bin" / script, root / "bin" / script)
        watcher = root / "bin/mx-watch.sh"
        watcher.write_text("#!/bin/sh\nexec sleep 30\n")
        watcher.chmod(0o755)
        fake = lab / "bin/codex.py"
        shutil.copy2(__file__, fake)
        fake.chmod(0o755)
        (fake.parent / "codex").symlink_to(fake)
        state = home / "state"
        env = dict(PATH=f"{lab / 'bin'}:{os.environ['PATH']}", HOME=str(lab / "user"),
                   CODEX_HOME=str(provider), MX_HOME=str(home), LC_ALL="C", MX_NUDGE="0")
        if "LLVM_PROFILE_FILE" in os.environ:
            env["LLVM_PROFILE_FILE"] = os.environ["LLVM_PROFILE_FILE"]

        def cli(*args, code=0, contains=None):
            result = subprocess.run([launcher, "chat", "codex", *args], cwd=home, env=env,
                                    text=True, capture_output=True, timeout=15)
            assert result.returncode == code, result.stderr
            if contains:
                assert contains in result.stderr, result.stderr
            return result

        def wait(test):
            deadline = time.monotonic() + 12
            while time.monotonic() < deadline:
                if test():
                    return
                time.sleep(0.025)
            raise AssertionError("managed launcher fixture timed out")

        def refuse(marker, reason):
            (provider / marker).touch()
            try:
                cli("--mx-app-server", code=2, contains=reason)
            finally:
                (provider / marker).unlink()

        refuse("exit-before-socket", "before opening its private socket")
        refuse("other-home", "different CODEX_HOME")
        refuse("requires-login", "needs sign-in")
        refuse("untrusted", "need native review")
        cli("--mx-app-server", OTHER, code=2, contains="workspace differs")

        settings = {"primary": {"harness": "codex", "model": "main-fixture", "effort": "high"}}
        subprocess.run([launcher, "models", "set", json.dumps(settings)], cwd=home,
                       env=env, capture_output=True, check=True)
        queue = state / ".wake-queue"
        queue.write_text("1\t1\tsignal\tfixture\taccepted report\n")
        (provider / "cold-thread-method").write_text("thread/resume" if resume else "thread/start")
        mode = ["--mx-app-server", THREAD] if resume else ["--mx-app-server"]
        with (lab / "owner.log").open("wb") as log:
            owner = subprocess.Popen([launcher, "chat", "codex", *mode],
                                     cwd=home, env=env, stdout=log, stderr=log)
        frontend = None
        route = None

        def attach(route):
            process = subprocess.Popen(
                [launcher, "chat", "codex", "--mx-codex-proxy", THREAD, route["socket"]],
                cwd=home, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            )

            class Pipes:
                read = process.stdout.read
                readline = process.stdout.readline
                write = process.stdin.write
                flush = process.stdin.flush

            stream = Pipes()
            upgrade(stream)
            assert rpc(stream, "initialize", {"capabilities": {"requiredHumanApproval": True}})["codexHome"] == str(provider)
            return process, stream

        def close_frontend():
            if frontend and frontend.poll() is None:
                try:
                    frontend.stdin.write(b"\x88\x80test")
                    frontend.stdin.flush()
                    frontend.wait(timeout=5)
                except (BrokenPipeError, subprocess.TimeoutExpired):
                    frontend.terminate()
                    frontend.wait(timeout=5)

        try:
            ready = state / ".codex-idle-hook-ready.json"
            wait(ready.is_file)
            options = json.loads((provider / "app-server-options").read_text())
            assert ('model="main-fixture"' in options) == (not resume)
            assert ('model_reasoning_effort="high"' in options) == (not resume)
            route = json.loads(ready.read_text())
            assert route["thread"] == THREAD and route["cwd"] == str(root)
            assert route["codex_home"] == str(provider)
            assert (state / ".lock").read_text().strip() == str(route["owner"]["pid"])
            cli("--mx-app-server", code=3, contains="another conversation owns")
            cli("--mx-codex-stop", THREAD, "/tmp/replaced.sock", code=3, contains="route was replaced")
            frontend, stream = attach(route)
            cli("--mx-codex-console", code=3, contains="another Multplx Codex frontend")
            assert rpc(stream, "thread/resume", {"threadId": THREAD})["thread"]["id"] == THREAD
            request = receive(stream)
            assert request["method"] == "item/commandExecution/requestApproval"
            assert request["params"]["threadId"] == THREAD
            assert not (provider / "submissions").exists()
            rpc(stream, "fixture/approve", {})
            wait((provider / "submissions").is_file)
            receipt = state / ".codex-idle-submission.json"
            wait(receipt.is_file)
            assert (provider / "submissions").read_text().splitlines() == [THREAD]
            assert queue.read_text().endswith("accepted report\n")
            close_frontend()
            cli("--mx-codex-stop", code=3, contains="unresolved queue")
            assert owner.poll() is None
            assert json.loads(receipt.read_text())["thread"] == THREAD

            cli("--mx-codex-console")
            frontend, stream = attach(route)
            rpc(stream, "fixture/settle", {})
            wait(lambda: not receipt.exists())
            close_frontend()
            cli("--mx-codex-stop", THREAD, route["socket"])
            owner.wait(timeout=8)
            assert not (state / ".codex-managed.json").exists()
            assert not (state / ".codex-idle-failure").exists()
            assert not queue.read_text()
        except Exception:
            print((lab / "owner.log").read_text(), file=sys.stderr)
            raise
        finally:
            close_frontend()
            if route and owner.poll() is None:
                os.kill(route["owner"]["pid"], signal.SIGTERM)
            try:
                owner.wait(timeout=8)
            except subprocess.TimeoutExpired:
                owner.kill()
                owner.wait()
                raise


if __name__ == "__main__":
    if Path(sys.argv[0]).name in ("codex", "codex.py"):
        fake_provider()
    else:
        def timeout(*_):
            raise TimeoutError("instrumented launcher test timed out")

        signal.signal(signal.SIGALRM, timeout)
        signal.alarm(60)
        binary, repo = map(Path, sys.argv[1:])
        run_test(binary, repo, resume=True)
        run_test(binary, repo, resume=False)
