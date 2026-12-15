#!/usr/bin/env bash
# Exercise the release supervisor with controlled watcher and terminal peers.
# The old source-only helpers cannot be used with the executable-only adapter.
set -eu
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
mx_test_tmproot_into TMP_ROOT mx-afk-submit
pid=
cleanup_submit() {
  if [ -n "$pid" ]; then
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
  mx_test_cleanup
}
trap cleanup_submit EXIT

cat > "$TMP_ROOT/watcher" <<'SH'
#!/usr/bin/env bash
set -eu
state=${MX_STATE_OVERRIDE:?}
if [ ! -f "$state/first" ]; then
  : > "$state/first"
  printf 'signal: %s/one.status\n' "$state"
else
  # A second watch proves the previous flush finished, even on refusal.
  : > "$state/second"
fi
SH
cat > "$TMP_ROOT/tmux" <<'SH'
#!/usr/bin/env bash
set -eu
state=${MX_STATE_OVERRIDE:?}
printf '%s\n' "$*" >> "$state/calls"
case "$1" in
  display-message) printf '0\n' ;;
  capture-pane)
    if [ -f "$state/first-enter" ] && [ ! -f "$state/second-enter" ]; then
      printf '› pending submission\n'
    else
      printf '› \n'
    fi ;;
  send-keys)
    if [ "$4" = Enter ]; then
      if [ -f "$state/first-enter" ]; then
        : > "$state/second-enter"
      else
        : > "$state/first-enter"
      fi
    fi ;;
  *) exit 1 ;;
esac
SH
chmod 700 "$TMP_ROOT/watcher" "$TMP_ROOT/tmux"

for mode in unsupported inactive swallowed; do
  home="$TMP_ROOT/$mode"
  state="$home/state"
  mkdir -p "$state"
  backend=tmux
  if [ "$mode" = unsupported ]; then backend=unsupported; fi
  if [ "$mode" != inactive ]; then printf '1\n' > "$state/.afk"; fi
  PATH="$TMP_ROOT:$PATH" MX_HOME="$home" MX_STATE_OVERRIDE="$state" \
    MX_SUPERVISE_WATCH_EXEC="$TMP_ROOT/watcher" MX_SUPERVISOR_BACKEND="$backend" \
    MX_SUPERVISOR_TARGET='%12' TMUX_PANE='%99' MX_INJECT_CONFIRM_SLEEP=0 MX_INJECT_CONFIRM_RETRIES=2 \
    "$ROOT/bin/mx-supervise-daemon.sh" > "$home/stdout" 2> "$home/stderr" &
  pid=$!
  for _ in {1..200}; do
    [ -f "$state/second" ] && break
    sleep 0.05
  done
  [ -f "$state/second" ] || fail "$mode never completed a watcher cycle: $(cat "$home/stderr")"
  kill -TERM "$pid"
  wait "$pid" || fail "$mode supervisor shutdown failed"
  pid=
  if [ "$mode" = swallowed ]; then
    [ "$(grep -c '^send-keys ' "$state/calls")" -eq 3 ] || fail 'expected one literal send and two Enter attempts'
    [ "$(grep -c '^send-keys -t %12 -l .*MULTPLX_OP: v1 away-supervisor' "$state/calls")" -eq 1 ] || fail 'digest was duplicated, unmarked or misrouted'
    [ "$(grep -c '^send-keys -t %12 Enter$' "$state/calls")" -eq 2 ] || fail 'Enter retry missed its exact recipient'
    [ ! -s "$state/.subsuper-escalations" ] || fail 'confirmed delivery left buffered work'
    pass 'one swallowed Enter retries only Enter on the exact supervisor target'
  else
    [ ! -e "$state/calls" ] || fail "$mode supervisor probed or wrote to a terminal"
    assert_grep 'one.status' "$state/.subsuper-escalations" "$mode supervisor lost buffered work"
    pass "$mode supervisor preserves the wake without terminal effects"
  fi
done
