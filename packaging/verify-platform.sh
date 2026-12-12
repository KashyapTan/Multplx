#!/bin/bash
# Both test runners and post-gate builders verify their own exact archive.
set -euo pipefail
test "$(git rev-parse HEAD)" = "$GITHUB_SHA"
git diff --exit-code HEAD
name="multplx-${RUNNER_OS}-${RUNNER_ARCH}"
package="$RUNNER_TEMP/$name"
bin/mx-release-package.sh "$package" target/release/mx
case "$RUNNER_OS" in
  macOS) (cd "$RUNNER_TEMP" && shasum -a 256 -c "$name.tar.gz.sha256") ;;
  Linux) (cd "$RUNNER_TEMP" && sha256sum -c "$name.tar.gz.sha256") ;;
  *) exit 1 ;;
esac
scratch=$(mktemp -d "$RUNNER_TEMP/platform.XXXXXXXX")
tar -xzf "$package.tar.gz" -C "$scratch"
extracted="$scratch/$name"
for binary in bin/mx bin/multplx runtime/target/release/mx; do
  cmp target/release/mx "$extracted/$binary"
done
python3 - "$package.provenance.json" "$(git rev-parse HEAD)" "$(rustc --version)" "$extracted/bin/mx" <<'PY'
import hashlib, json, os, pathlib, sys
destination, revision, toolchain, extracted = sys.argv[1:]
def record(commit, binary):
    return {
        "revision": commit, "os": os.environ["RUNNER_OS"], "arch": os.environ["RUNNER_ARCH"],
        "toolchain": toolchain, "binary_sha256": hashlib.sha256(pathlib.Path(binary).read_bytes()).hexdigest(),
    }
path = pathlib.Path(destination)
path.write_text(json.dumps(record(revision, "target/release/mx"), sort_keys=True) + "\n")
if json.loads(path.read_text()) != record(os.environ["GITHUB_SHA"], extracted):
    raise SystemExit("platform archive does not match this revision, runner or binary")
PY

# Exercise both the producer and the extracted standalone installer. Neither
# may write to an operational home or an existing installation.
smoke_install() {
  local executable=$1 source=$2 root=$3
  local paths=(--bin-dir "$root/bin" --config-dir "$root/config" --data-dir "$root/data")
  "$executable" launcher-install --package "$source" "${paths[@]}"
  "$root/bin/multplx" paths
  "$executable" launcher-install --uninstall "${paths[@]}"
}
smoke_install target/release/mx "$package" "$scratch/producer"
smoke_install "$extracted/bin/mx" "$extracted" "$scratch/boundary"
