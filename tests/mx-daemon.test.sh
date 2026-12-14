#!/usr/bin/env bash
# The supervisor adapter execs the Rust owner, so never source it as a library.
set -eu
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
. "$ROOT/bin/mx-supervisor-target-lib.sh"

out=$(MX_SUPERVISOR_BACKEND=unsupported TMUX_PANE='%9' discover_supervisor_backend)
[ "$out" = unsupported ] || fail "explicit backend was silently redirected to $out"
out=$(MX_SUPERVISOR_TARGET=explicit:target TMUX_PANE='%9' discover_supervisor_target)
[ "$out" = explicit:target ] || fail "explicit supervisor target was replaced by $out"

out=$(MX_SUPERVISOR_BACKEND='' TMUX_PANE='%9' discover_supervisor_backend)
[ "$out" = tmux ] || fail "expected tmux for an inherited pane, got $out"
out=$(MX_SUPERVISOR_TARGET='' TMUX_PANE='%9' discover_supervisor_target)
[ "$out" = '%9' ] || fail "inherited pane was replaced by $out"

if out=$(MX_SUPERVISOR_BACKEND='' TMUX_PANE='' discover_supervisor_backend); then
  fail "bare backend fallback must signal missing ownership"
fi
[ "$out" = tmux ] || fail "unexpected fallback backend: $out"
if out=$(MX_SUPERVISOR_TARGET='' TMUX_PANE='' discover_supervisor_target); then
  fail "bare target fallback must signal missing ownership"
fi
[ "$out" = broker:0 ] || fail "unexpected fallback target: $out"
pass 'explicit supervisor identity takes precedence and defaults never prove ownership'

exec "$ROOT/tests/mx-supervise-daemon-native.test.sh"
