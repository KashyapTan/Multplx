"""Seal nested code before its manifest and outer signature. Build machine only."""
import ctypes
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys


def require(condition, reason):
    if not condition:
        sys.exit(reason)


def run(*argv):
    return subprocess.check_output(argv, text=True)


# First-parent counts are comparable only within the original project history.
PROJECT_ROOT_COMMIT = "152e73f6f7b631c5591bc4c4a679ae115ce49075"


def tap_version(root):
    """Use formula.sh's numbering only for known first-parent mainline sources."""
    def git(*args):
        return subprocess.check_output(
            ["git", "--no-optional-locks", "--no-replace-objects", *args], cwd=root,
            text=True, timeout=10, stderr=subprocess.DEVNULL).strip()

    try:
        if (Path(git("rev-parse", "--show-toplevel")).resolve() != root.resolve()
                or git("rev-parse", "--is-shallow-repository") != "false"
                or git("status", "--porcelain", "--untracked-files=normal")):
            return None
        if not re.fullmatch(r"(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)"
                            r"KashyapTan/Multplx(?:\.git)?/?", git("remote", "get-url", "origin"), re.I):
            return None
        head = git("rev-parse", "--verify", "HEAD")
        history = git("rev-list", "--first-parent", head).splitlines()
        if not history or history[-1] != PROJECT_ROOT_COMMIT:
            return None
        refs = git("for-each-ref", "--format=%(refname)", "refs/remotes/origin/main",
                   "refs/heads/main", "refs/tags/brew-" + head).splitlines()
        for branch in ("refs/remotes/origin/main", "refs/heads/main"):
            if branch in refs:
                if head in git("rev-list", "--first-parent", branch).splitlines():
                    return str(len(history))
                break
        tag = "refs/tags/brew-" + head
        if tag in refs and git("rev-parse", tag + "^{commit}") == head:
            return str(len(history))
    except (OSError, subprocess.SubprocessError, UnicodeError):
        pass
    return None


def provision(contents, team, identifier):
    """Only the GUI owns the default data-protection keychain group."""
    profile = Path(os.environ["MULTPLX_PROVISIONING_PROFILE"])
    app_id = team + "." + identifier
    data = subprocess.check_output(["/usr/bin/security", "cms", "-D", "-i", profile])
    payload = plistlib.loads(data)
    rights = payload["Entitlements"]
    require(team in payload["TeamIdentifier"]
            and rights["com.apple.application-identifier"] == app_id
            and not rights.get("com.apple.security.get-task-allow", False)
            and any(group in (team + ".*", app_id) for group in rights["keychain-access-groups"]),
            "The provisioning profile does not authorize this app's keychain.")
    shutil.copyfile(profile, contents / "embedded.provisionprofile")
    entitlements = contents.parent.parent / "Keychain.plist"
    entitlements.write_bytes(plistlib.dumps({
        "com.apple.application-identifier": app_id,
        "com.apple.developer.team-identifier": team,
        "keychain-access-groups": [app_id],
    }))
    return ["--entitlements", entitlements]


def seal(app, channel, identity, version, build):
    suffix = {"development": ".dev", "testing": ".tests", "homebrew": ".brew", "release": ""}[channel]
    identifier = "com.kashyaptan.multplx" + suffix
    contents = app / "Contents"
    resources = contents / "Resources"
    info = contents / "Info.plist"
    metadata = plistlib.loads(info.read_bytes())
    metadata.update(CFBundleIdentifier=identifier, MultplxChannel=channel, CFBundleVersion=build,
                    CFBundleShortVersionString=version)
    if channel in ("development", "release"):
        source = tap_version(Path(__file__).resolve().parents[2])
        if source is not None:
            metadata["MultplxTapVersion"] = source
    # Only the public GitHub App client ID belongs in the signed bundle.
    client = os.environ.get("MULTPLX_GITHUB_CLIENT_ID")
    if client and channel != "testing":
        require(re.fullmatch(r"Iv[A-Za-z0-9._-]{4,126}", client), "Expected a public GitHub App client ID.")
        metadata["MultplxGitHubClientID"] = client
    options = ["/usr/bin/codesign", "--force", "--sign", identity]
    entitlements = []
    if identity != "-":
        team = os.environ["MULTPLX_TEAM_ID"]
        metadata["MultplxTeamIdentifier"] = team
        options += ["--options", "runtime"]
        if channel == "release":
            options += ["--timestamp"]
            entitlements = provision(contents, team, identifier)
    elif channel == "release":
        sys.exit("A distribution identity is required.")
    info.write_bytes(plistlib.dumps(metadata))
    if channel in ("development", "release"):
        label = identifier + ".service"
        service = Path("LaunchAgents") / (label + ".plist")
        plist = plistlib.loads(service.read_bytes())
        require(plist["Label"] == label and plist["MachServices"] == {label: True}
                and plist["BundleProgram"] == "Contents/MacOS/MultplxService"
                and not ({"KeepAlive", "RunAtLoad", "Program", "ProgramArguments"} & plist.keys()),
                "Unexpected LaunchAgent activation or target.")
        agents = contents / "Library/LaunchAgents"
        agents.mkdir(parents=True)
        shutil.copyfile(service, agents / service.name)

    roles = {"MacOS/multplx-host": "host", "MacOS/MultplxService": "service"}
    if channel != "homebrew":
        roles["Helpers/git"] = "git"
    for path in contents.rglob("*"):
        require(not path.is_symlink(), f"Unexpected symbolic link: {path.name}")
        if path.is_file() and os.access(path, os.X_OK):
            name = str(path.relative_to(contents))
            require(name in roles or name == "MacOS/Multplx" or
                    (channel == "homebrew" and name in ("Resources/RuntimeSetup.sh", "Resources/mx", "Resources/multplx")),
                    f"Unexpected executable: {name}")
    files = {}
    for name, role in roles.items():
        binary = contents / name
        run(*options, "--identifier", identifier + "." + role, binary)
        files[name] = hashlib.sha256(binary.read_bytes()).hexdigest()
    manifest = dict(identifier=identifier, version=version, channel=channel, build=int(build),
                    protocolMin=1, protocolMax=1, schemaMin=1, schemaMax=1, files=files)
    (resources / "RuntimeManifest.json").write_text(json.dumps(manifest, sort_keys=True) + "\n")
    run(*options, *entitlements, app)
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", app)
    validator = app.parent / "verify"
    run("swiftc", "Sources/HostBridge/BundleManifest.swift", "Packaging/Verify.swift", "-o", validator)
    run(validator, app)
    return identifier


def place(app, identifier, mode):
    # A first install is exclusive. Repeated dist builds swap atomically on the same volume.
    dest = app.parent.parent / app.name
    exists = dest.exists() or dest.is_symlink()
    if exists:
        require(mode != "--install" and not dest.is_symlink()
                and plistlib.loads((dest / "Contents/Info.plist").read_bytes())["CFBundleIdentifier"] == identifier,
                "A different app occupies the destination.")
    libc = ctypes.CDLL(None, use_errno=True)
    flags = 0x02 if exists else 0x04  # RENAME_SWAP or RENAME_EXCL
    if libc.renamex_np(os.fsencode(app), os.fsencode(dest), flags):
        raise OSError(ctypes.get_errno(), "Cannot place the staged app")
    if mode in ("--ui-tests", "--ui-coverage"):
        for peer in ("codex", "claude", "cursor-agent"):
            os.replace(app.parent / peer, dest.parent / peer)


if __name__ == "__main__":
    bundle, channel, identity, version, build, mode = sys.argv[1:]
    app = Path(bundle)
    place(app, seal(app, channel, identity, version, build), mode)
