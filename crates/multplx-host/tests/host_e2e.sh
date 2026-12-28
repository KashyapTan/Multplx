#!/bin/bash
# From the repository root. --build-only emits the host and Codex peer paths.
# --build-ui-peers additionally pins and emits the Claude and Cursor peers.
# Default also tests the release host without the fixture capability.
# --coverage adds the same controlled cases to an existing workspace
# measurement. Only the host and its tests use the instrumented target.
set -euo pipefail
mode="${1:-}"
ui_peers=0
case "$#:$mode" in
  0:|1:--build-only|1:--coverage) ;;
  1:--build-ui-peers) ui_peers=1; mode=--build-only ;;
  *) echo "usage: $0 [--build-only|--build-ui-peers|--coverage]" >&2; exit 2 ;;
esac
if [[ $mode != --coverage ]]; then
  export CARGO_BUILD_JOBS=2
fi
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target}"
[[ $CARGO_TARGET_DIR == /* ]] || CARGO_TARGET_DIR="$PWD/$CARGO_TARGET_DIR"
unset MULTPLX_TEST_CLI_PROFILE MULTPLX_TEST_CODEX_SHA256 MULTPLX_TEST_CODEX_PEER
unset MULTPLX_TEST_CODEX_VERSION MULTPLX_TEST_CODEX_NEXT MULTPLX_TEST_CODEX_NEXT_SHA256
unset MULTPLX_TEST_CLAUDE_SHA256 MULTPLX_TEST_CURSOR_SHA256 MULTPLX_TEST_CURSOR_NODE_SHA256
unset MULTPLX_TEST_CLAUDE_PEER MULTPLX_TEST_CURSOR_PEER
if [[ -z $mode ]]; then
  cargo build --locked --release -p multplx-host --bin multplx-host
fi
# The controlled UI can rehearse a replacement using the same two pinned
# executables. Keep the second one in the build target, outside the app.
if [[ $mode != --build-only || $ui_peers == 1 ]]; then
  MULTPLX_TEST_CODEX_VERSION=0.177.4 cargo build --locked -p multplx-host --example host_e2e_peer
  export MULTPLX_TEST_CODEX_NEXT="$CARGO_TARGET_DIR/host_e2e_next"
  cp "$CARGO_TARGET_DIR/debug/examples/host_e2e_peer" "$MULTPLX_TEST_CODEX_NEXT"
  pin="$(shasum -a 256 "$MULTPLX_TEST_CODEX_NEXT")"
  export MULTPLX_TEST_CODEX_NEXT_SHA256="${pin%% *}"
fi
fixture_build=(cargo build --locked -p multplx-host)
if [[ $mode == --build-only ]]; then
  # Each cold Mac fixture verifies the host and client before replying to
  # hello. Keep the debug host and its checks, but optimize SHA-256 so this
  # work fits the bridge's existing reply deadline on hosted runners.
  fixture_build+=(--config 'profile.dev.package.sha2.opt-level=3')
fi
"${fixture_build[@]}" --example host_e2e_peer >&2
peer="$CARGO_TARGET_DIR/debug/examples/host_e2e_peer"
host="$CARGO_TARGET_DIR/debug/multplx-host"
export MULTPLX_TEST_CODEX_PEER="$peer"
if [[ -z $mode ]]; then
  cargo test --locked --release -p multplx-host --test host_e2e
fi
if [[ $mode != --build-only || $ui_peers == 1 ]]; then
  "${fixture_build[@]}" --example host_e2e_claude_peer --example host_e2e_cursor_peer >&2
  export MULTPLX_TEST_CLAUDE_PEER="$CARGO_TARGET_DIR/debug/examples/host_e2e_claude_peer"
  export MULTPLX_TEST_CURSOR_PEER="$CARGO_TARGET_DIR/debug/examples/host_e2e_cursor_peer"
  pin="$(shasum -a 256 "$MULTPLX_TEST_CLAUDE_PEER")"
  export MULTPLX_TEST_CLAUDE_SHA256="${pin%% *}"
  pin="$(shasum -a 256 "$MULTPLX_TEST_CURSOR_PEER")"
  export MULTPLX_TEST_CURSOR_NODE_SHA256="${pin%% *}"
fi
export MULTPLX_TEST_CLI_PROFILE=1
pin="$(shasum -a 256 "$peer")"
export MULTPLX_TEST_CODEX_SHA256="${pin%% *}"
if [[ $mode == --coverage ]]; then
  runner=(cargo llvm-cov --locked --no-report)
else
  "${fixture_build[@]}" --features host-fixtures --bin multplx-host >&2
  runner=(cargo test --locked)
fi
if [[ $mode == --build-only ]]; then
  printf '%s\n' "$host" "$peer"
  if [[ $ui_peers == 1 ]]; then
    printf '%s\n' "$MULTPLX_TEST_CLAUDE_PEER" "$MULTPLX_TEST_CURSOR_PEER"
  fi
else
  unset MX_CAPACITY_CASE MX_CAPACITY_COUNT
  "${runner[@]}" -p multplx-host --features host-fixtures --test host_e2e -- \
    --include-ignored --test-threads=1 --color=never --format=pretty | awk '
      { print }
      /^test ui_discovery::only_pinned_peers_in_opted_in_ui_workspaces_are_detected .* ok$/ { ui_discovery = 1 }
      /^test controlled::accounts::claude_cli_login .* ok$/ { claude = 1 }
      /^test controlled::accounts::cursor_cli_login .* ok$/ { cursor = 1 }
      /^test controlled::accounts::(claude|cursor)_(scoped_decision|stop_resume_and_steer|nested_question_and_answer) .* ok$/ { sessions++ }
      /^test controlled::accounts::recovery::(claude|cursor)_(crash_does_not_replay|changed_identity_cannot_receive_retained_work) .* ok$/ { recovery++ }
      /^test controlled::accounts::recovery::cursor_(replaced_profile|requires_current_consent).* ok$/ { consent++ }
      /^test controlled::accounts::borrowed_profiles_never_fall_back_to_private_login .* ok$/ { borrowed = 1 }
      /^test controlled::accounts::expired_cli_(claude|cursor) .* ok$/ { expired++ }
      /^test controlled::cli::disconnect_is_local_after_restart_and_preserves_the_thread_binding .* ok$/ { cli = 1 }
      /^test controlled::cli::four_workers_share_cli_profile .* ok$/ { workers = 1 }
      /^test controlled::library::(codex|claude|cursor)_clean_cli .* ok$/ { matrix++ }
      /^test controlled::library::managed_image_result_.* ok$/ { managed_image = 1 }
      /^test controlled::library::shared_catalog_call_.* ok$/ { large_shared = 1 }
      /^test controlled::library::conversation::.* ok$/ { registration = 1 }
      /^test controlled::library::startup::.* ok$/ { startup++ }
      /^test controlled::library::compatibility::.* ok$/ { compatibility++ }
      /^test controlled::library::(codex|claude|cursor)_cli .* ok$/ { shared++ }
      /^test controlled::library::(skip_|denied_|project_|checkout_).* ok$/ { controls++ }
      /^test controlled::enterprise::(codex|claude|cursor)_orchestrator .* ok$/ { pairs += 3 }
      /^test controlled::enterprise::mid_turn_peer_loss_.* ok$/ { loss = 1 }
      /^test controlled::enterprise::cursor_ambiguous_store_.* ok$/ { store = 1 }
      /^test controlled::enterprise::cursor_workspace_trust_.* ok$/ { trust = 1 }
      /^test controlled::enterprise::claude_discovery_.* ok$/ { connector = 1 }
      /^test controlled::enterprise::native_apps_.* ok$/ { apps = 1 }
      /^test controlled::enterprise::timeout_before_submission_.* ok$/ { retry = 1 }
      /^test controlled::enterprise::paged_discovery_.* ok$/ { pages = 1 }
      /^test controlled::workflow::(identical_messages|cursor_starts|conversational_servers|hidden_question)_.* ok$/ { workflows++ }
      /^test controlled::side_chat::.* ok$/ { side_chats++ }
      /^test controlled::peers::.* ok$/ { peer_messages++ }
      /^test controlled::individual::.* ok$/ { individual++ }
      /^test controlled::personal::.* ok$/ { personal++ }
      /^test controlled::capacity::probe .* ok$/ { capacity = 1 }
      /^test controlled::failed_target_.* ok$/ { stale = 1 }
      /^test controlled::stopping_and_steering_.* ok$/ { nested = 1 }
      /^test controlled::crash_after_.* ok$/ { crash = 1 }
      /^test controlled::external_provider_loss_.* ok$/ { update = 1 }
      /^test controlled::continuity::.* ok$/ { continuity++ }
      /^test controlled::handoff::.* ok$/ { handoffs++ }
      /^test controlled::results::(codex|claude|cursor)_large_results .* ok$/ { results++ }
      /^test controlled::results::local_output_.* ok$/ { local_image = 1 }
      /^test controlled::results::scoped_native_calls_.* ok$/ { scoped_native = 1 }
      /^test controlled::results::native_consent_remains_mandatory .* ok$/ { mandatory = 1 }
      /^test controlled::results::read_only_denies_an_ordinary_native_operation .* ok$/ { restrictive = 1 }
      /^test controlled::results::recovery::verified_exit_.* ok$/ { interrupted++ }
      END {
        if (!(managed_image && local_image && scoped_native && results == 3 && mandatory && restrictive && interrupted == 5)) exit 1
        if (side_chats < 5) exit 1
        if (peer_messages < 5) exit 1
        if (individual < 3) exit 1
        if (handoffs < 5) exit 1
        if (!(ui_discovery && pages && registration && workflows == 4)) exit 1
        if (!(pairs == 9 && loss && apps && retry && trust && connector && store)) exit 1
        if (!(startup == 3 && compatibility == 3 && expired == 2 && workers)) exit 1
        if (!(large_shared && matrix == 3 && shared == 3 && controls == 4)) exit 1
        if (!(claude && cursor && borrowed && cli && sessions == 6 && recovery == 4 && consent == 2)) exit 1
        if (!(personal >= 4 && capacity && stale && nested && crash && update && continuity >= 4)) exit 1
      }
    '
  if [[ $mode == --coverage ]]; then
    echo "MX_HOST_E2E coverage ok"
  else
    echo "MX_HOST_E2E ok"
  fi
fi
