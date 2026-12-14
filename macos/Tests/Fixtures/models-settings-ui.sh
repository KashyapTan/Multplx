#!/bin/bash
# test-ui.sh owns this disposable workspace. Only the app invokes the providers.
set -euo pipefail
root="$2/settings-models"
[[ "$HOME" == "$root/user" && "$MX_HOME" == "$root/data/multplx/home" && "$MX_MACOS_EXECUTABLE" == "$root/bin/mx" ]]

case "$1" in
setup)
  # Shadow every provider (including Cursor's agent alias) so discovery never
  # falls through to a developer's Homebrew installation.
  cat >"$root/provider" <<'PROVIDER'
#!/bin/bash
set -eu
command=$(basename "$0")
case "$command $*" in
  "codex login status")
    if [[ -f "$HOME/codex-session" ]]; then echo 'Logged in using ChatGPT' >&2
    else echo 'Not logged in' >&2; exit 1; fi ;;
  "codex login")
    [[ -t 0 ]] || exit 1
    echo 'codex login' >>"$HOME/actions"
    touch "$HOME/codex-session" ;;
  "codex debug models --bundled")
    echo '{"models":[{"slug":"gpt-5.4","visibility":"list"}]}' ;;
  "claude auth status --json") echo '{"loggedIn":true}' ;;
  "agent status --format json"|"cursor-agent status --format json")
    echo '{"status":"unauthenticated","isAuthenticated":false}' ;;
  "agent login"|"cursor-agent login")
    [[ -t 0 ]] || exit 1
    echo 'cursor login' >>"$HOME/actions"
    # Wait on the sign-in terminal until the user clicks Cancel.
    read -r -t 60 _ ;;
  "pi --list-models --no-extensions") echo 'No models available.' ;;
  "pi auth login openai-codex")
    echo 'pi auth login openai-codex' >>"$HOME/actions"
    exit 1 ;;
  *) exit 64 ;;
esac
PROVIDER
  for name in codex claude cursor-agent pi brew; do
    install -m 755 "$root/provider" "$root/bin/$name"
  done
  ln -sf cursor-agent "$root/bin/agent"
  ;;
verify)
  diff -u - "$HOME/actions" <<'ACTIONS'
codex login
cursor login
pi auth login openai-codex
ACTIONS
  "$MX_MACOS_EXECUTABLE" models get | /usr/bin/python3 -I -c '
import json, sys
actual = json.load(sys.stdin)
expected = {
    "primary": {"harness": "codex", "model": "gpt-5.4", "effort": "high"},
    "worker": {"harness": "claude", "model": "sonnet", "effort": "medium"},
    "researcher": {"harness": "codex", "model": "gpt-5.4-mini", "effort": "low"},
}
if actual != expected:
    sys.exit(f"Unexpected model defaults after saving and cancelling: {actual}")
'
  ;;
*) exit 2 ;;
esac
