#!/usr/bin/env bash
# mx-supervisor-target-lib.sh - the single owner of supervisor-pane discovery.
#
# The away-mode daemon (bin/mx-supervise-daemon.sh) must know which pane runs
# broker itself, both to inject escalations into it and, for the daemon, to
# validate that target at startup. The script-owned away launcher
# (bin/mx-afk-launch.sh) must resolve the SAME maintainer pane BEFORE it creates a
# separate, non-visible terminal for the daemon, so it can pass that pane in as
# MX_SUPERVISOR_TARGET (otherwise the daemon, running in its own terminal, would
# auto-discover its OWN pane and inject there instead of into the maintainer's).
#
# Because both callers need the identical resolution, it lives here once. The
# function names and precedence are unchanged from when this logic lived inline
# in bin/mx-supervise-daemon.sh, so its unit tests (tests/mx-daemon.test.sh)
# keep exercising the same names after the daemon sources this file.

# Legacy tmux fallback for an unconfigured supervisor.
MX_SUPERVISOR_TARGET_DEFAULT="broker:0"
MX_SUPERVISOR_BACKEND_DEFAULT="tmux"

# discover_supervisor_target: resolve the pane running broker. Priority:
#   1. Explicit MX_SUPERVISOR_TARGET paired with discover_supervisor_backend.
#   2. TMUX_PANE inherited from the supervisor.
#   3. MX_SUPERVISOR_TARGET_DEFAULT for the legacy tmux session.
#      Returns 1 so the caller can warn.
discover_supervisor_target() {
  if [ -n "${MX_SUPERVISOR_TARGET:-}" ]; then
    printf '%s' "$MX_SUPERVISOR_TARGET"
    return 0
  fi
  if [ -n "${TMUX_PANE:-}" ]; then
    printf '%s' "$TMUX_PANE"
    return 0
  fi
  printf '%s' "$MX_SUPERVISOR_TARGET_DEFAULT"
  return 1
}

# Preserve explicit backend names for validation. Never coerce an unsupported
# override into a tmux target. With no override or pane, signal the fallback.
discover_supervisor_backend() {
  if [ -n "${MX_SUPERVISOR_BACKEND:-}" ]; then
    printf '%s' "$MX_SUPERVISOR_BACKEND"
    return 0
  fi
  if [ -n "${TMUX_PANE:-}" ]; then
    printf 'tmux'
    return 0
  fi
  printf '%s' "$MX_SUPERVISOR_BACKEND_DEFAULT"
  return 1
}
