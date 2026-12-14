#!/bin/bash
# Leave the saved local server in place for inspection after the signed app exits.
set -euo pipefail
root="${2:?expected fixture directory}/settings-mcp-local"
[[ "$root" == /* && "$HOME" == "$root/user" && "$XDG_CONFIG_HOME" == "$root/config" &&
   "$CODEX_HOME" == "$HOME/.codex" && "$CLAUDE_CONFIG_DIR" == "$HOME/.claude" &&
   "$PI_CODING_AGENT_DIR" == "$HOME/.pi/agent" && "$MX_MACOS_EXECUTABLE" == "$root/bin/mx" ]] ||
    { echo "Expected an isolated local MCP profile" >&2; exit 1; }
command="$root/commands/inert-server"
case "${1:?expected setup or verify}" in
    setup)
        mkdir -p "$root/commands"
        printf '#!/bin/sh\nexit 1\n' > "$command"
        chmod 700 "$command"
        ;;
    verify)
        "$MX_MACOS_EXECUTABLE" mcp list --json > "$root/inventory.json"
        /usr/bin/python3 -I - "$root" <<'PY'
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
user = root / "user"
command = str(root / "commands/inert-server")
inventory = json.loads((root / "inventory.json").read_bytes())
assert not inventory["warnings"], inventory["warnings"]
server, = inventory["servers"]
assert server["managed"] and server["name"] == "local-proof" and server["transport"] == "stdio"
assert sorted((h["harness"], h["status"]) for h in server["harnesses"]) == [
    (p, "configured") for p in ("claude", "codex", "cursor", "pi")
]
# Discovery checks all four ownership fingerprints. Check the actual executable and argument too.
codex = (user / ".codex/config.toml").read_text()
assert codex.count(command) == codex.count("--verbose") == 1
for path in (".claude/.claude.json", ".cursor/mcp.json", ".pi/agent/mcp.json"):
    entry = json.loads((user / path).read_bytes())["mcpServers"]["local-proof"]
    assert entry["command"] == command and entry["args"] == ["--verbose"], path
PY
        ;;
    *) exit 2 ;;
esac
