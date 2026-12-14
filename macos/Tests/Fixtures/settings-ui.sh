#!/bin/bash
# XCUITest drives the app but cannot write to its disposable profiles.
set -euo pipefail
action=$1
fixture=$2
app=$3
directory=$(cd "$(dirname "$0")" && pwd)
result=0
for pane in models usage mcp mcp-local skills projects; do
  root="$fixture/settings-$pane"
  user="$root/user"
  workspace="$root/data/multplx/home"
  script="$directory/$pane-settings-ui.sh"
  profile=(
    /usr/bin/env -i "HOME=$user" "CFFIXED_USER_HOME=$user"
    "PATH=$root/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    "XDG_BIN_HOME=$root/bin" "XDG_CONFIG_HOME=$root/config" "XDG_DATA_HOME=$root/data"
    "CODEX_HOME=$user/.codex" "CLAUDE_CONFIG_DIR=$user/.claude" "PI_CODING_AGENT_DIR=$user/.pi/agent"
    "CURSOR_CONFIG_DIR=$user/.cursor"
  )
  if [[ $action == setup ]]; then
    mkdir "$root"
    mkdir -p "$user/.codex"
    "${profile[@]}" /bin/bash "$app/Contents/Resources/RuntimeSetup.sh" install
    for tool in codex claude cursor-agent pi; do
      install -m 755 "$directory/chat-provider.py" "$root/bin/$tool"
    done
    ln -s cursor-agent "$root/bin/agent"
  fi
  profile+=(
    "MX_HOME=$workspace" "MX_MACOS_EXECUTABLE=$root/bin/mx" "MX_VIZ_IDLE_SECS=30"
    "MX_TEST_CHAT_HOME=$workspace" "MX_TEST_CHAT_ROOT=$root"
  )
  case "$action" in
    setup|verify)
      echo "$action Settings fixture $pane"
      (cd "$directory/../../.." && "${profile[@]}" /bin/bash "$script" "$action" "$fixture") || result=1
      ;;
    stop)
      if [[ -e "$workspace/state/.viz/server.run" ]]; then
        "${profile[@]}" "$root/bin/mx" viz stop || result=1
      fi
      ;;
    *) exit 2 ;;
  esac
done
exit "$result"
