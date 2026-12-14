#!/bin/bash
# The fixture owner seeds a managed removal and checks the signed app's actual provider files.
set -euo pipefail
root="${2:?expected fixture directory}/settings-mcp"
[[ "$root" == /* && "$HOME" == "$root/user" && "$XDG_CONFIG_HOME" == "$root/config" &&
   "$CODEX_HOME" == "$HOME/.codex" && "$CLAUDE_CONFIG_DIR" == "$HOME/.claude" &&
   "$PI_CODING_AGENT_DIR" == "$HOME/.pi/agent" && "$MX_MACOS_EXECUTABLE" == "$root/bin/mx" ]] ||
    { echo "Expected an isolated MCP settings profile" >&2; exit 1; }

cursor="$HOME/.cursor/mcp.json"
others=("$CODEX_HOME/config.toml" "$CLAUDE_CONFIG_DIR/.claude.json" "$PI_CODING_AGENT_DIR/mcp.json")
case "${1:?expected setup or verify}" in
    setup)
        mkdir -p "$HOME/.cursor" "$CODEX_HOME" "$CLAUDE_CONFIG_DIR" "$PI_CODING_AGENT_DIR" "$root/expected"
        printf '# Codex fixture\n' > "${others[0]}"
        printf '{"fixture":"Claude"}\n' > "${others[1]}"
        printf '{"fixture":"Pi"}\n' > "${others[2]}"
        cp "${others[@]}" "$root/expected/"
        cat > "$cursor" <<'JSON'
{"fixture":"Cursor","mcpServers":{"manual":{"url":"https://manual.invalid/mcp"}}}
JSON
        "$MX_MACOS_EXECUTABLE" mcp add --json <<'JSON'
{"name":"retire","targets":["cursor"],"transport":"http","url":"https://retire.invalid/mcp"}
JSON
        ;;
    verify)
        for profile in "${others[@]}"; do cmp "$root/expected/${profile##*/}" "$profile"; done
        "$MX_MACOS_EXECUTABLE" mcp list --json > "$root/inventory.json"
        /usr/bin/python3 -I - "$cursor" "$root/inventory.json" <<'PY'
import json
import pathlib
import sys

profile, inventory = (json.loads(pathlib.Path(path).read_bytes()) for path in sys.argv[1:])
assert profile == {"fixture": "Cursor", "mcpServers": {
    "manual": {"url": "https://manual.invalid/mcp"},
    "archive": {"url": "https://archive.invalid/mcp"},
}}, "Unexpected Cursor profile after adding archive and removing retire"
assert not inventory["warnings"], inventory["warnings"]
assert sorted((s["name"], s["managed"]) for s in inventory["servers"]) == [
    ("archive", True), ("manual", False)
], "MCP ownership did not survive rediscovery"
PY
        ;;
    *) exit 2 ;;
esac
