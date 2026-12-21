#!/bin/bash
# Explicit, one-tier-at-a-time W6 probe. Run at repository root using a
# dedicated developer target. Never feed the resulting host into a bundle.
set -euo pipefail
case "${1:-}:${2:-}" in
  independent:1|independent:5|independent:10|independent:20|\
  chain:1|chain:5|chain:10|chain:20|active:1|active:2|active:5|active:10|active:20|\
  burst:50|idle:50|faults:5) ;;
  *) echo "usage: $0 independent|chain 1|5|10|20, active 1|2|5|10|20, burst|idle 50, or faults 5" >&2; exit 2 ;;
esac
[[ $# == 2 ]] || exit 2
export CARGO_BUILD_JOBS=2
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target/host-capacity}"
[[ $CARGO_TARGET_DIR == /* ]] || CARGO_TARGET_DIR="$PWD/$CARGO_TARGET_DIR"
unset MULTPLX_TEST_CODEX_SHA256 MULTPLX_TEST_CLAUDE_SHA256 MULTPLX_TEST_CURSOR_SHA256
unset MULTPLX_TEST_CLI_PROFILE MULTPLX_TEST_CURSOR_NODE_SHA256
cargo build --locked --release -p multplx-host --bin multplx-host
paths="$(bash crates/multplx-host/tests/host_e2e.sh --build-only)"
export MULTPLX_TEST_CLI_PROFILE=1
export MULTPLX_TEST_CODEX_PEER="${paths##*$'\n'}"
pin="$(shasum -a 256 "$MULTPLX_TEST_CODEX_PEER")"
export MULTPLX_TEST_CODEX_SHA256="${pin%% *}"
export MX_CAPACITY_CASE="$1" MX_CAPACITY_COUNT="$2"
echo "fixture $pin"
cargo test --locked -p multplx-host --features host-fixtures --test host_e2e -- \
  --ignored --exact controlled::capacity::probe --nocapture --test-threads=1 --color=never | awk '
    { print; fflush() }
    /MX_CAPACITY_RESULT / { seen = 1 }
    END { if (!seen) exit 1 }
  '
