"""Out-of-process fixture owner for the sandboxed XCTest runner.

Owns only disposable files beside each workspace. Never reads/writes private
host state or invokes the app. UI actions use the app's normal host channel.
"""
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer
import fcntl
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys
import time

CASES = {"native-plugin", "routing", "providers", "github", "pulls", "enterprise", "start", "projects",
         "signed-out", "conflict", "settings",
         "library", "compatibility", "startup", "bulk-skills", "preferences", "previews"}
FLAGS = {"discover-codex", "offline", "restore", "finish-login", "finish-wait", "finish-main", "finish-scope",
         "finish-leaf", "foreign-queue", "hold-ready", "release-ready", "hold-catalog", "release-catalog", "drop-active"}
CONFIG = b'[mcp_servers.documents]\nurl = "https://example.invalid/mcp"\n'
GIT_ENV = {"PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"}


def git(repo, *args):
    return subprocess.check_output(["/usr/bin/git", "-C", repo, *args], env=GIT_ENV)


def settings_inputs(root):
    for directory, text in (("Original", "Record the invoice."), ("Conflict", "Replace the invoice.")):
        path = root / "imports" / directory
        path.mkdir(parents=True)
        (path / "SKILL.md").write_text(f"---\nname: aaa-invoice\ndescription: {text}\n---\n{text}\n")
        (path / "notes.txt").write_text(text)
    exports = root / "exports"
    exports.mkdir()
    header = "Date,Model,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output Tokens,Total Tokens,Cost,Currency"
    for name, total in [("mismatch", 99), ("dashboard", 36000)]:
        rows = []
        for age, model in [(1, "fixture"), (13, "previous")]:
            date = (datetime.now(timezone.utc) - timedelta(days=age)).strftime("%Y-%m-%dT%H:%M:%SZ")
            rows.append(f"{date},{model},1000,20000,10000,5000,{total},$0.35,USD")
        (exports / (name + ".csv")).write_text("\n".join([header, *rows, ""]))
    (root / "commands").mkdir()
    script = root / "commands/inert-server"
    script.write_text('#!/bin/sh\ntouch "$(dirname "$0")/executed"\nexit 1\n')
    script.chmod(0o700)


def skill(parent, name):
    folder = parent / "skills" / name
    (folder / "references").mkdir(parents=True)
    (folder / "SKILL.md").write_text(
        f"---\nname: {name}\ndescription: Read the {name} guide.\n---\nSee references/guide.md.\n")
    (folder / "references/guide.md").write_text(f"Reference for {name}.\n")


def library_inputs(root):
    user = root / "user"
    skill(user / ".codex", "annual-report")
    skill(user / ".claude", "format-notes")
    (user / ".cursor").mkdir()
    script = root / "commands/inert-server"
    script.parent.mkdir()
    script.write_text('#!/usr/bin/python3\nfrom pathlib import Path\nPath(__file__).with_name("executed").touch()\n')
    script.chmod(0o700)
    (user / ".cursor/mcp.json").write_text(json.dumps({"mcpServers": {
        "archive": {"command": str(script)},
        "receipts": {"url": "https://receipts.invalid/mcp",
                     "headers": {"Authorization": "Bearer ${env:RECEIPTS_KEY}"}},
        "disabled": {"url": "https://example.invalid/mcp", "disabled": True},
        "legacy": {"url": "https://example.invalid/mcp", "type": "sse"},
        "relocated": {"command": str(script), "cwd": str(root / "commands/working")},
    }}))
    sessions = user / ".codex/sessions"
    sessions.mkdir()
    (sessions / "Invoice.jsonl").write_text(
        '{"type":"session_meta","payload":{"id":"invoice","cwd":"/tmp/Acme"}}\n'
        '{"type":"event_msg","payload":{"type":"user_message","message":"Check the invoice"}}\n'
        '{"type":"event_msg","payload":{"type":"agent_message","message":"Invoice total is 42."}}\n')


def compatibility_inputs(root):
    commands = root / "commands"
    commands.mkdir(mode=0o700)
    profile = root / "user/.codex"
    bundle = profile / "skills/monthly-sales"
    (bundle / "scripts").mkdir(parents=True)
    (bundle / "references").mkdir()
    (bundle / "SKILL.md").write_text(
        "---\nname: monthly-sales\ndescription: Summarize sales.\nenvironments: [test]\n---\n"
        "Use scripts/run.sh with references/select.sql.\n")
    (bundle / "references/select.sql").write_text("SELECT 42;\n")
    wrapper = commands / "inventory-wrapper"
    for script in (wrapper, bundle / "scripts/run.sh"):
        script.write_text(f'#!/bin/sh\n: > "{commands}/executed"\nexit 1\n')
        script.chmod(0o700)
    (profile / "config.toml").write_text(
        '[mcp_servers.invoices]\nurl = "http://127.0.0.1:31419/v1/invoices/export"\n'
        f'[mcp_servers.inventory]\ncommand = "{wrapper}"\nargs = ["--offline"]\ncwd = "{commands}"\n'
        '_scanner_original_command = "historical"\n'
        'env = { MODE = "sample" }\nenv_vars = ["LIBRARY_FIXTURE_MISSING_KEY"]\n')


def startup_input(root):
    commands = root / "commands"
    commands.mkdir(mode=0o700)
    server = commands / "local-ledger"
    server.write_text('''#!/usr/bin/python3
import fcntl, json, sys
from pathlib import Path

assert Path.cwd() == Path(__file__).parent
lease = (Path.cwd().parent / ".host-e2e/live-ledger").open("ab")
fcntl.flock(lease, fcntl.LOCK_SH)
for line in sys.stdin:
    request = json.loads(line)
    if request["method"] == "notifications/initialized":
        lease.write(b"1")
        lease.flush()
        continue
    if "id" not in request:
        continue
    result = {"tools": []}
    if request["method"] == "initialize":
        result = {"protocolVersion": request["params"]["protocolVersion"], "capabilities": {"tools": {}},
                  "serverInfo": {"name": "local-ledger", "version": "1"}}
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
''')
    server.chmod(0o700)


def assignments(port):
    # The controlled model translates ordinary chat requests into mx_delegate.
    # Keep the worker text separate from the user request to verify delivery scope.
    scripts = {}

    def add(name, request, text, role="researcher", project=None):
        item = dict(id=name.lower().replace(" ", "-"), name=name, role=role, text=text)
        if project:
            item["project_id"] = {"name": project}
        scripts[f"Ask {name} to {request}."] = [item]

    for name in ("Writer", "Observer"):
        add(name, "wait for instructions", "wait")
    add("Researcher", "ask about the release date", "question")
    add("Researcher", "report progress and ask about the release date", "progress-then-question")
    add("Writer", "review the original", "original")
    add("Writer", "write a memo", "private note")
    add("Writer review", "write a memo", "private note")
    add("Lead", "coordinate a review", "coordinate a review", "coordinator")
    add("Writer", "review the document", "review the document")
    if port is not None:
        add("Writer", "review the local preview", f"fixture project http://127.0.0.1:{port}/")
    for name in ("First", "Second"):
        add(name, "check store-web permissions", "permission", "implementer", "store-web")
    return scripts


def preview_inputs(root, controls):
    # XCTest can give the app its own service temporary directory. Use
    # the synthetic user's home, outside the private Workspace directory.
    reports = root / "user" / "Local reports"
    reports.mkdir(mode=0o700)
    page, plan, notes = reports / "Status board.html", reports / "Plan.md", reports / "Notes.txt"
    page.write_text("<!doctype html><h1>Release dashboard</h1><p>Seven checks passed.</p>")
    plan.write_text("# Rollout checklist\n\nRead the [Notes](Notes.txt) before shipping.\n")
    notes.write_text("Keep the old build available.\n")
    base = reports.as_uri().removeprefix("file://")
    links = (f"[Dashboard]({page.as_uri()}) · [Plan]({base}/Plan.md)\n\n"
             f"[Notes](sandbox:{base}/Notes.txt) · [Missing]({base}/Missing.txt)")
    flow = ("Proposed rollout\n\n```mermaid\nflowchart LR\n  A[Build] --> B[Verify]\n```\n\n"
            f"Read the [Plan]({plan.as_uri()}) before deploying.")
    card = ("Ordinary sample\n\n```html\n<code>Example only</code>\n```\n\n"
            "Current status\n\n```html-preview\n<h1>Ready for release</h1>\n```\n\nEnd of report.")
    (controls / "preview-artifact").write_text(links)
    (controls / "finish-leaf").touch(mode=0o600, exist_ok=False)
    (controls / "delegations").write_text(json.dumps({
        "Show the release files.": [dict(id="writer", name="Writer", role="researcher", text=links)],
        "Share the file receipt.": [dict(id="reporter", name="Reporter", role="researcher", text="investigate")],
        "Prepare the release review.": [
            dict(id="planner", name="Planner", role="researcher", text=flow),
            dict(id="designer", name="Designer", role="researcher", text=card),
        ]
    }))


class Fixture:
    def __init__(self, base, peer):
        self.base = base
        self.peer = peer
        self.port = None
        self.token = secrets.token_hex(32)
        self.roots = set()
        self.files = {}
        self.repos = {}
        self.profiles = []

    def create(self, root, profile):
        root.mkdir(mode=0o700)
        self.roots.add(root)
        controls = root / ".host-e2e"
        controls.mkdir(mode=0o700)
        shutil.copyfile(self.peer, controls / "codex")
        (controls / "codex").chmod(0o700)
        (root / "user").mkdir(mode=0o700)
        (root / "user/.codex").mkdir()
        (root / "user/.codex/config.toml").write_bytes(CONFIG)
        (root / "note.txt").write_text("Fixture invoice notes.\n")
        (root / "Remove me.txt").write_text("Do not send")
        poison = root / "poison"
        poison.mkdir()
        for name in ("mx", "multplx", "tmux", "brew", "codex", "claude", "cursor-agent"):
            script = poison / name
            script.write_text('#!/bin/sh\necho "$0" >> "$HOME/forbidden"\nexit 88\n')
            script.chmod(0o700)
        for name in (".zshrc", ".zprofile", ".bash_profile"):
            (root / "user" / name).write_text('echo startup >> "$HOME/forbidden"\n')
        if profile in ("signed-out", "enterprise", "preferences", "native-plugin"):
            (controls / profile).touch()
        if profile in ("start", "projects", "preferences"):
            (controls / "delegations").write_text(json.dumps(assignments(self.port)))
        if profile == "routing":
            # The peer proposes one task and omits all model fields. The
            # host must use the user's direction or request a choice.
            (controls / "preferences").touch(mode=0o600, exist_ok=False)
            (controls / "delegations").write_text(json.dumps({
                "Use Codex for compact for task A.": [
                    {"id": "a", "name": "Task A", "role": "researcher", "text": "Investigate A"}
                ]
            }))
        if profile == "providers":
            # Only this case opts in to account previews for all three pinned peers.
            # Copy the executables before creating any discovery markers.
            for name in ("claude", "cursor-agent"):
                source = self.peer.with_name(name)
                if source.is_symlink() or not source.is_file() or not os.access(source, os.X_OK):
                    raise ValueError("Missing controlled provider peer")
                shutil.copyfile(source, controls / name)
                (controls / name).chmod(0o700)
            for name in ("codex", "claude", "cursor"):
                (controls / ("discover-" + name)).touch(mode=0o600, exist_ok=False)
        if profile in ("github", "pulls"):
            (controls / "discover-github").touch(mode=0o600, exist_ok=False)
        if profile == "pulls":
            # Only the children see URLs. The main conversation cannot satisfy
            # a session-wide lookup, even if its own prompt is echoed back.
            (controls / "delegations").write_text(json.dumps({
                "Review both proposals.": [
                    dict(id="writer", name="Writer", role="researcher",
                         text="Review https://github.com/tools/common/pull/1 and https://github.com/tools/common/pull/2"),
                    dict(id="designer", name="Designer", role="researcher",
                         text="Review https://github.com/Tools/Common/pull/1 and https://github.com/tools/common/pull/3")
                ]
            }))
        if profile == "previews":
            preview_inputs(root, controls)
            for marker in ("preview-artifact", "finish-leaf", "delegations"):
                self.files[controls / marker] = (controls / marker).read_bytes()
        if profile == "conflict":
            # An unrelated file at the proposed root is never available for initialization.
            (root / "Workspace").write_text("Unrelated data.\n")
        else:
            # Foundation canonicalizes /private/var to /var only for an existing
            # path. Match the app's temporary directory without relaxing its checks.
            (root / "Workspace").mkdir(mode=0o700)
        if profile == "compatibility":
            compatibility_inputs(root)
            self.profiles.append(root / "user/.codex")
        if profile == "startup":
            startup_input(root)
        if profile == "library":
            library_inputs(root)
            self.profiles.extend(root / "user" / name for name in (".codex", ".claude", ".cursor"))
        if profile == "bulk-skills":
            profile_dir = root / "user/.codex"
            self.profiles.append(profile_dir)
            skill(profile_dir, "annual-report")
            for index in range(1, 32):
                skill(profile_dir, f"annual-report-{index:02}")
        if profile in ("projects", "library"):
            for name in ("store-api", "store-web"):
                repo = root / "Local Checkouts" / name
                repo.mkdir(parents=True)
                git(repo, "init", "-q")
                (repo / "README").write_text(name)
                git(repo, "add", "README")
                if profile == "library" and name == "store-api":
                    skill(repo / ".agents", "project-api")
                    git(repo, "add", ".agents")
                git(repo, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                    "commit", "-qm", "Base")
                self.repos[repo] = git(repo, "rev-parse", "HEAD")
        if profile == "settings":
            settings_inputs(root)
        for path in root.rglob("*"):
            if path.is_file() and ".git" not in path.parts and controls not in path.parents:
                self.files[path] = path.read_bytes()

    def verify(self):
        deadline = time.monotonic() + 5
        for root in self.roots:
            for lease in (root / ".host-e2e").glob("live-*"):
                if lease.is_symlink():
                    raise RuntimeError("Invalid peer lease")
                with lease.open("rb") as handle:
                    while True:
                        try:
                            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                            break
                        except BlockingIOError:
                            if time.monotonic() >= deadline:
                                raise RuntimeError(f"Controlled peer still running in {root.name}")
                            time.sleep(0.05)
            for name in ("user/forbidden", "user/.cursor/usage.csv", "user/.claude/.claude.json",
                         "commands/executed", "user/.local/bin/multplx", "user/.local/bin/mx"):
                if os.path.lexists(root / name):
                    raise RuntimeError(f"Unexpected side effect in {root.name}/{name}")
        for profile in self.profiles:
            if profile.is_symlink() or any(
                    path.is_symlink() or (path.is_file() and path.name != ".DS_Store" and path not in self.files)
                    for path in profile.rglob("*")):
                raise RuntimeError(f"Unexpected profile change in {profile}")
        for path, before in self.files.items():
            if path.is_symlink() or path.read_bytes() != before:
                raise RuntimeError(f"Modified input {path}")
        for repo, head in self.repos.items():
            if git(repo, "rev-parse", "HEAD") != head or git(repo, "status", "--porcelain"):
                raise RuntimeError(f"Changed borrowed checkout {repo}")

    def request(self, path):
        match = re.fullmatch(r"/([0-9a-f]{64})/(mx-ui-[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12})/([a-z-]+)", path)
        if not match or not secrets.compare_digest(self.token, match[1]):
            raise ValueError("Unknown request")
        root, command = self.base / match[2], match[3]
        controls = root / ".host-e2e"
        if command in CASES and root not in self.roots:
            self.create(root, command)
        elif root not in self.roots or root.is_symlink() or controls.is_symlink():
            raise ValueError("Unknown workspace")
        elif command in FLAGS:
            (controls / command).touch(exist_ok=False)
        elif command == "revise-skill":
            # Change a reviewed input once between review and Apply. The
            # test runner cannot supply a path, file contents or command.
            folder = root / "user/.codex/skills/annual-report/references"
            if folder / "guide.md" not in self.files or folder.resolve() != folder:
                raise ValueError("Unknown skill")
            revision = folder / "revision.md"
            with revision.open("xb") as file:
                file.write(b"Updated annual report.\n")
            self.files[revision] = b"Updated annual report.\n"
        elif command == "restore-directory":
            folder = root / "commands"
            if root / "user/.cursor/mcp.json" not in self.files or folder.resolve() != folder:
                raise ValueError("Unknown command directory")
            (folder / "working").mkdir(mode=0o700)
        elif command == "ledger":
            # Count actual MCP handshakes independently of the app's displayed state.
            lease = controls / "live-ledger"
            if root / "commands/local-ledger" not in self.files or lease.is_symlink():
                raise ValueError("Unknown server")
            if not lease.exists():
                return {"state": "new", "handshakes": 0}
            with lease.open("rb") as handle:
                try:
                    fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    state = "stopped"
                except BlockingIOError:
                    state = "running"
                count = handle.read(3)
            if not re.fullmatch(b"1{0,2}", count):
                raise ValueError("Unexpected local server launches")
            return {"state": state, "handshakes": len(count)}
        elif command == "events":
            log = controls / "events"
            if log.is_symlink():
                raise ValueError("Invalid event log")
            # The last event may still be in flight. Read complete records only.
            lines = log.read_bytes().split(b"\n")[:-1] if log.exists() else []
            return [json.loads(line) for line in lines]
        else:
            raise ValueError("Unknown command")
        return []


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass  # Keep the per-run capability out of build logs.

    def setup(self):
        super().setup()
        self.connection.settimeout(3)

    def do_POST(self):
        try:
            body = json.dumps(self.server.fixture.request(self.path)).encode()
        except (OSError, ValueError):
            self.send_error(400)
            return
        self.send_response(200)
        self.send_header("Content-type", "application/json")
        self.send_header("Content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def serve(base, peer):
    owner = os.getppid()
    fixture = Fixture(base, peer)
    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        fixture.port = server.server_port
        server.fixture = fixture
        server.timeout = 0.25
        (base / "token").write_text(fixture.token)
        (base / "port").write_text(str(server.server_port))
        while os.getppid() == owner and not (base / "finish").exists():
            server.handle_request()
        fixture.verify()
        if not fixture.roots:
            raise RuntimeError("No UI fixtures requested")


if __name__ == "__main__":
    serve(Path(sys.argv[1]), Path(sys.argv[2]))
