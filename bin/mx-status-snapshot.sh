#!/usr/bin/env bash
# Stable executable adapter for the Rust-owned catch-up projection.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/mx-rust-runtime.sh"
MX_RUST_SOURCE_ROOT="$(cd -P "$SCRIPT_DIR/.." && pwd -P)"; export MX_RUST_SOURCE_ROOT
rust_bin=$(mx_rust_runtime_bin) || exit $?
exec "$rust_bin" session mx-status-snapshot.sh "$@"
