#!/usr/bin/env bash
# Build an isolated, version-matched Multplx release package from tracked assets.
set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd -P)
OUTPUT=${1:-}
BINARY=${2:-$ROOT/target/release/mx}

if [ -z "$OUTPUT" ] || [ "${3+x}" = x ]; then
  printf 'usage: %s OUTPUT_DIRECTORY [RELEASE_BINARY]\n' "$0" >&2
  exit 2
fi
case "$OUTPUT" in /*) ;; *) OUTPUT=$PWD/$OUTPUT ;; esac
case "$BINARY" in /*) ;; *) BINARY=$PWD/$BINARY ;; esac
[ -x "$BINARY" ] || { printf 'multplx: release binary is not executable: %s\n' "$BINARY" >&2; exit 2; }
[ ! -e "$OUTPUT" ] || { printf 'multplx: output already exists: %s\n' "$OUTPUT" >&2; exit 2; }

VERSION=$(sed -n 's/^version = "\([^"]*\)"/\1/p' "$ROOT/Cargo.toml" | head -n 1)
[ -n "$VERSION" ] || { printf 'multplx: could not read workspace version\n' >&2; exit 1; }
OS=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$OS" in darwin) OS=macos ;; linux) ;; *) printf 'multplx: unsupported package OS: %s\n' "$OS" >&2; exit 2 ;; esac
ARCH=$(uname -m)
case "$ARCH" in arm64) ARCH=aarch64 ;; x86_64|aarch64) ;; *) printf 'multplx: unsupported package architecture: %s\n' "$ARCH" >&2; exit 2 ;; esac

contract=$ROOT/cli/Runtime/AGENTS.md
if [ ! -f "$contract" ] || [ -L "$contract" ]; then
  printf 'multplx: release contract is missing (expected cli/Runtime/AGENTS.md)\n' >&2
  exit 1
fi

mkdir -p "$OUTPUT/bin" "$OUTPUT/runtime"
cp "$BINARY" "$OUTPUT/bin/multplx"
chmod 755 "$OUTPUT/bin/multplx"
cp "$BINARY" "$OUTPUT/bin/mx"
chmod 755 "$OUTPUT/bin/mx"
mkdir -p "$OUTPUT/runtime/target/release"
cp "$BINARY" "$OUTPUT/runtime/target/release/mx"
chmod 755 "$OUTPUT/runtime/target/release/mx"
printf '%s\n' "$VERSION" >"$OUTPUT/VERSION"
printf '%s-%s\n' "$OS" "$ARCH" >"$OUTPUT/PLATFORM"
cp "$contract" "$OUTPUT/runtime/AGENTS.md"
cp "$contract" "$OUTPUT/runtime/CLAUDE.md"

# Keep local contract and skill links valid after flattening. Repository-only
# guidance must never lead a reader to the installed operating contract.
copy_guide() {
  sed -E \
    -e 's@]\((\.\./)*(AGENTS\.md|macos/Runtime/AGENTS\.md)\)@](https://github.com/KashyapTan/Multplx/blob/main/\2)@g' \
    -e 's@]\(((\.\./)*)cli/Runtime/@](\1@g' "$1" > "$2"
}

# Contributor context is loaded only when developing Multplx itself.
for reference in CONTRIBUTING.md VISION.md; do
  if [ -f "$ROOT/$reference" ]; then
    copy_guide "$ROOT/$reference" "$OUTPUT/runtime/$reference"
  fi
done

# Strip only the runtime source prefix. Never package contributor settings.
while IFS= read -r -d '' source; do
  relative=${source#cli/Runtime/}
  case "$relative" in
    docs/calm-mode-feasibility.md|docs/mx-test-*.json) continue ;;
  esac
  target=$OUTPUT/runtime/$relative
  mkdir -p "$(dirname -- "$target")"
  case "$relative" in
    docs/*.md) copy_guide "$ROOT/$source" "$target" ;;
    *) cp "$ROOT/$source" "$target" ;;
  esac
  # Materialize the Claude skills alias so every packaged path is verifiable.
  case "$relative" in
    .agents/skills/*)
      alias_path=$OUTPUT/runtime/.claude/skills/${relative#.agents/skills/}
      mkdir -p "$(dirname -- "$alias_path")"
      cp "$target" "$alias_path" ;;
  esac
done < <(git -C "$ROOT" ls-files -z -- \
  bin share docs workflows skills cli/Runtime/.agents/skills cli/Runtime/.claude/settings.json \
  cli/Runtime/.codex cli/Runtime/.cursor cli/Runtime/.pi)

(
  cd "$OUTPUT"
  find . -type f ! -name SHA256SUMS -print0 \
    | LC_ALL=C sort -z \
    | while IFS= read -r -d '' file; do
        relative=${file#./}
        if [ -x "$file" ]; then mode=0755; else mode=0644; fi
        if command -v shasum >/dev/null 2>&1; then
          digest=$(shasum -a 256 "$file" | awk '{print $1}')
        else
          digest=$(sha256sum "$file" | awk '{print $1}')
        fi
        printf '%s\t%s\t%s\n' "$digest" "$mode" "$relative"
      done >SHA256SUMS
)

archive=$OUTPUT.tar.gz
tar -C "$(dirname -- "$OUTPUT")" -czf "$archive" "$(basename -- "$OUTPUT")"
if command -v shasum >/dev/null 2>&1; then
  (cd "$(dirname -- "$archive")" && shasum -a 256 "$(basename -- "$archive")" >"$(basename -- "$archive").sha256")
else
  (cd "$(dirname -- "$archive")" && sha256sum "$(basename -- "$archive")" >"$(basename -- "$archive").sha256")
fi
printf '%s\n' "$archive"
