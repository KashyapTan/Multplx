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
unset MULTPLX_TEST_CODEX_SHA256 MULTPLX_TEST_CODEX_PEER
unset MULTPLX_TEST_CLAUDE_SHA256 MULTPLX_TEST_CURSOR_SHA256
if [[ $# == 0 ]]; then
  cargo build --locked --release -p multplx-host --bin multplx-host
  cargo test --locked --release -p multplx-host --test host_e2e
fi
cargo build --locked -p multplx-host --example host_e2e_peer >&2
peer="$CARGO_TARGET_DIR/debug/examples/host_e2e_peer"
host="$CARGO_TARGET_DIR/debug/multplx-host"
pin="$(shasum -a 256 "$peer")"
export MULTPLX_TEST_CODEX_SHA256="${pin%% *}"
export MULTPLX_TEST_CODEX_PEER="$peer"
cargo build --locked -p multplx-host --features host-fixtures --bin multplx-host >&2
if [[ $# == 1 ]]; then
  printf '%s\n' "$host" "$peer"
else
  cargo test --locked -p multplx-host --features host-fixtures --test host_e2e -- \
    --include-ignored --test-threads=1
  echo "MX_HOST_E2E ok"
fi
