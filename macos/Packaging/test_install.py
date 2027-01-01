"""Exercise a Finder-style copy and a fresh private home without launching a GUI or registering services."""
import json
import os
from pathlib import Path
import plistlib
import select
import shutil
import subprocess
import sys


def require(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def request(process, key, operation, reject=False, **fields):
    message = dict(v=1, id=key, op=operation, **fields)
    process.stdin.write(json.dumps(message).encode() + b"\n")
    process.stdin.flush()
    for _ in range(20):
        require(select.select([process.stdout], [], [], 15)[0], "Host response timed out")
        frame = json.loads(process.stdout.readline(1048578))
        if frame.get("id") == key:
            require((frame["type"] == "error") == reject, f"{operation} failed: {frame.get('code')}")
            return frame
    raise RuntimeError("Missing response")


def check_install(source, scratch, verifier):
    app = scratch / "Mac Test" / "Applications" / source.name
    app.parent.mkdir(parents=True)
    shutil.copytree(source, app, symlinks=True)
    contents = app / "Contents"
    resources = contents / "Resources"
    host = contents / "MacOS/multplx-host"
    git = contents / "Helpers/git"
    plist = plistlib.loads((contents / "Info.plist").read_bytes())
    channel = plist["MultplxChannel"]
    require(channel in ("development", "release", "testing"), "Standalone app expected")
    references = [entry for entry in plist.get("UTExportedTypeDeclarations", [])
                  if entry.get("UTTypeIdentifier") == "app.multplx.chat-reference"]
    require(len(references) == 1 and "public.data" in references[0].get("UTTypeConformsTo", []),
            "Missing the chat reference drag type in the signed app")
    for path in contents.rglob("*"):
        require(not path.is_symlink() and path.name not in {
            "mx", "multplx", "package.tar.gz", "RuntimeSetup.sh", "Homebrew.sh", "codex", "tmux",
            "herdr", "cmux", "brew", "host_e2e_peer"
        }, f"Unexpected file {path.name}")
    app_binary = (contents / "MacOS/Multplx").read_bytes()
    for retired in (b"SwiftTerm", b"PersonalShell", b"CompanionBrowser"):
        require(retired not in app_binary, f"Retired workspace tool in app: {retired.decode()}")
    if channel != "testing":
        require(b"MX_UI_TEST_HOME" not in app_binary and b"MX_UI_TEST_LINK_PORT" not in app_binary
                and b".host-e2e" not in host.read_bytes(), "Unexpected test code in app")
    for name in ("Multplx-LICENSE", "Runtime/AGENTS.md", "Git/COPYING", "Git/NOTICE", "Git/BuildRecipe.txt",
                 "Fonts/Montserrat[wght].ttf", "Fonts/Montserrat-Italic[wght].ttf",
                 "Fonts/Montserrat-Latin.woff2", "Fonts/OFL.txt", "Fonts/NOTICE.txt"):
        require((resources / name).is_file(), "Missing " + name)
    subprocess.run([verifier, app], check=True)
    account = scratch / "User"
    poison = account / "old Homebrew/bin"
    poison.mkdir(parents=True)
    for program in "git mx multplx brew bash zsh tmux cmux herdr gh jq codex claude cursor".split():
        trap = poison / program
        trap.write_text('#!/bin/sh\necho invoked >> "$HOME/tripped"\nexit 77\n')
        trap.chmod(0o755)
    sentinels = {p.name: p.read_bytes() for p in poison.iterdir()}
    (account / ".zshrc").write_text('echo invoked >> "$HOME/tripped"\n')
    env = dict(HOME=str(account), PATH=str(poison), MX_MACOS_EXECUTABLE=str(poison / "mx"),
               MULTPLX_HOME=str(account / "foreign"), TMPDIR=str(scratch),
               HERDR_ENV="1", HERDR_MANAGED="1", HERDR_SESSION="test", HERDR_PANE_ID="w1:p2",
               MX_HERDR_BIN=str(poison / "herdr"), MX_BACKEND="herdr",
               TMUX=str(account / "missing.sock") + ",1,0", TMUX_PANE="%42",
               CMUX_SOCKET_PATH=str(account / "missing-cmux.sock"))
    project = account / "Café project"
    project.mkdir()
    git_env = dict(env, GIT_EXEC_PATH=str(git.parent), GIT_CONFIG_NOSYSTEM="1",
                   GIT_TEMPLATE_DIR=str(resources / "Git/share/git-core/templates"),
                   GIT_TERMINAL_PROMPT="0", PATH="")
    for args in (["init", "-q"], ["-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                  "commit", "--allow-empty", "-qm", "fixture"],
                 ["worktree", "add", "-q", "--detach", str(account / "work tree")],
                 ["worktree", "list", "--porcelain"]):
        subprocess.run([git, *args], env=git_env, cwd=project, check=True,
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, timeout=15)
    controls = account / ".host-e2e"
    controls.mkdir(mode=0o700)
    home = account / "Workspace"
    command = [host, "--home", home, "--stdio"]
    for attempt in range(2):
        # A restarted process must see the same private home and project with a new owner.
        with subprocess.Popen(command, env=env, cwd=account, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, bufsize=0) as process:
            try:
                snapshot = request(process, "hello", "hello")["snapshot"]
                require(snapshot["service"] == "foreground" and not snapshot["read_only"], "Host unavailable")
                if attempt == 0:
                    owner, root = snapshot["owner_id"], snapshot["home_id"]
                    other = subprocess.run(command, input=b"", env=env, cwd=account, capture_output=True, timeout=15)
                    require(other.returncode != 0 and not other.stdout, "Second writer admitted")
                    result = request(process, "register", "add_project",
                                     target=snapshot["agents"][0]["target"], path=str(project))
                    require(result["type"] == "receipt", "Project registration was not acknowledged")
                else:
                    require(owner != snapshot["owner_id"] and root == snapshot["home_id"]
                            and len(snapshot["projects"]) == 1, "Owner or state recovery failed")
                    target = snapshot["agents"][0]["target"]
                    candidate = controls / "codex"
                    peer = source.parent / "codex"
                    if channel == "testing":
                        require(peer.is_file() and not peer.is_symlink(), "Missing controlled UI peer")
                        shutil.copy2(peer, candidate)
                        with candidate.open("ab") as f:
                            f.write(b"changed")
                    else:
                        shutil.copy2(host, candidate)
                    request(process, "wrong-peer", "adopt_provider", reject=True,
                            provider="codex", target=target, path=str(candidate))
                    if channel == "testing":
                        shutil.copy2(peer, candidate)
                        adopted = request(process, "right-peer", "adopt_provider", provider="codex",
                                          target=target, path=str(candidate))
                        require(adopted["type"] == "receipt" and adopted["status"] != "pending"
                                and not (controls / "events").exists(), "Peer was started or not verified")
                process.stdin.close()
                require(process.wait(timeout=15) == 0, "Private host shutdown failed")
            finally:
                if process.poll() is None:
                    process.kill()
    for path in ("tripped", "foreign", ".local", ".config", "bin"):
        require(not (account / path).exists(), "Unexpected setup or external program")
    require({p.name: p.read_bytes() for p in poison.iterdir()} == sentinels, "Existing installation changed")

    # Use only the disposable copy for negative checks.
    def refused():
        result = subprocess.run([verifier, app], stdout=subprocess.DEVNULL)
        require(result.returncode == 1, "Damaged app was accepted or verifier crashed")

    original = host.read_bytes()
    host.unlink()
    refused()
    host.write_bytes(original + b"damaged")
    host.chmod(0o755)
    refused()
    host.write_bytes(original)
    subprocess.run([verifier, app], check=True)
    (resources / "Runtime/AGENTS.md").write_text("changed")
    refused()
    print("Verified standalone copy, private Git, fresh home, exclusive owner, recovery and tamper refusal")


if __name__ == "__main__":
    check_install(*(Path(arg).resolve() for arg in sys.argv[1:]))
