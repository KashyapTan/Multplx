#!/bin/bash
# From the repository root. --build-only emits the two controlled UI fixture
# paths. Default also tests the release host without the fixture capability.
set -euo pipefail
case "$*" in
  ""|--build-only) ;;
  *) echo "usage: $0 [--build-only]" >&2; exit 2 ;;
esac
export CARGO_BUILD_JOBS=2
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target}"
[[ $CARGO_TARGET_DIR == /* ]] || CARGO_TARGET_DIR="$PWD/$CARGO_TARGET_DIR"
unset MULTPLX_TEST_CLI_PROFILE MULTPLX_TEST_CODEX_SHA256 MULTPLX_TEST_CODEX_PEER
unset MULTPLX_TEST_CODEX_VERSION MULTPLX_TEST_CODEX_NEXT MULTPLX_TEST_CODEX_NEXT_SHA256
unset MULTPLX_TEST_CLAUDE_SHA256 MULTPLX_TEST_CURSOR_SHA256 MULTPLX_TEST_CURSOR_NODE_SHA256
unset MULTPLX_TEST_CLAUDE_PEER MULTPLX_TEST_CURSOR_PEER
if [[ $# == 0 ]]; then
  cargo build --locked --release -p multplx-host --bin multplx-host
  MULTPLX_TEST_CODEX_VERSION=0.177.4 cargo build --locked -p multplx-host --example host_e2e_peer
  export MULTPLX_TEST_CODEX_NEXT="$CARGO_TARGET_DIR/host_e2e_next"
  cp "$CARGO_TARGET_DIR/debug/examples/host_e2e_peer" "$MULTPLX_TEST_CODEX_NEXT"
  pin="$(shasum -a 256 "$MULTPLX_TEST_CODEX_NEXT")"
  export MULTPLX_TEST_CODEX_NEXT_SHA256="${pin%% *}"
fi
cargo build --locked -p multplx-host --example host_e2e_peer >&2
peer="$CARGO_TARGET_DIR/debug/examples/host_e2e_peer"
host="$CARGO_TARGET_DIR/debug/multplx-host"
export MULTPLX_TEST_CODEX_PEER="$peer"
if [[ $# == 0 ]]; then
  cargo test --locked --release -p multplx-host --test host_e2e
  cargo build --locked -p multplx-host --example host_e2e_claude_peer --example host_e2e_cursor_peer
  export MULTPLX_TEST_CLAUDE_PEER="$CARGO_TARGET_DIR/debug/examples/host_e2e_claude_peer"
  export MULTPLX_TEST_CURSOR_PEER="$CARGO_TARGET_DIR/debug/examples/host_e2e_cursor_peer"
  pin="$(shasum -a 256 "$MULTPLX_TEST_CLAUDE_PEER")"
  export MULTPLX_TEST_CLAUDE_SHA256="${pin%% *}"
  pin="$(shasum -a 256 "$MULTPLX_TEST_CURSOR_PEER")"
  export MULTPLX_TEST_CURSOR_NODE_SHA256="${pin%% *}"
  export MULTPLX_TEST_CLI_PROFILE=1
fi
pin="$(shasum -a 256 "$peer")"
export MULTPLX_TEST_CODEX_SHA256="${pin%% *}"
cargo build --locked -p multplx-host --features host-fixtures --bin multplx-host >&2
if [[ $# == 1 ]]; then
  printf '%s\n' "$host" "$peer"
else
  unset MX_CAPACITY_CASE MX_CAPACITY_COUNT
  cargo test --locked -p multplx-host --features host-fixtures --test host_e2e -- \
    --include-ignored --test-threads=1 --color=never --format=pretty | awk '
      { print }
      /^test controlled::accounts::claude_private_login .* ok$/ { claude = 1 }
      /^test controlled::accounts::cursor_private_login .* ok$/ { cursor = 1 }
      /^test controlled::accounts::(claude|cursor)_(scoped_decision|stop_resume_and_steer|nested_question_and_answer) .* ok$/ { sessions++ }
      /^test controlled::accounts::recovery::(claude|cursor)_(crash_does_not_replay|changed_identity_cannot_receive_retained_work) .* ok$/ { recovery++ }
      /^test controlled::accounts::recovery::cursor_(replaced_profile|requires_current_consent).* ok$/ { consent++ }
      /^test controlled::capacity::probe .* ok$/ { capacity = 1 }
      /^test controlled::failed_target_.* ok$/ { stale = 1 }
      /^test controlled::stopping_and_steering_.* ok$/ { nested = 1 }
      /^test controlled::crash_after_.* ok$/ { crash = 1 }
      /^test controlled::external_provider_loss_.* ok$/ { update = 1 }
      /^test controlled::continuity::.* ok$/ { continuity++ }
      END {
        if (!(claude && cursor && sessions == 6 && recovery == 4 && consent == 2)) exit 1
        if (!(capacity && stale && nested && crash && update && continuity >= 4)) exit 1
      }
    '
  echo "MX_HOST_E2E ok"
fi
