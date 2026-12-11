#!/bin/bash
# Prove ordering, retry and refusal with throwaway local repositories only.
set -euo pipefail
lab=$(mktemp -d "${TMPDIR:-/tmp}/multplx-publication.XXXXXXXX")
trap 'rm -rf "$lab"' EXIT
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
git init -q -b tap "$lab/tap"
git -C "$lab/tap" commit --allow-empty -qm initial
git clone -q --bare "$lab/tap" "$lab/destination"
git init -q -b main "$lab/project"
mkdir "$lab/project/packaging"
cp -R packaging/homebrew "$lab/project/packaging/"
git -C "$lab/project" add packaging
git -C "$lab/project" commit -qm first
first=$(git -C "$lab/project" rev-parse HEAD)
git -C "$lab/project" commit --allow-empty -qm second
second=$(git -C "$lab/project" rev-parse HEAD)
git -C "$lab/project" remote add origin "$lab/project"
digest=$(printf 'a%.0s' {1..64})
if (cd "$lab/project" && GITHUB_SHA="$first" packaging/homebrew/formula.sh "$digest"); then exit 1; fi
publish() {
  git -C "$lab/project" checkout -q "$1"
  export GITHUB_SHA=$1
  scratch=$(mktemp -d "$lab/stage.XXXXXXXX")
  (cd "$lab/project" && packaging/homebrew/formula.sh "$2" > "$scratch/multplx.rb")
  (cd "$lab/project" && packaging/homebrew/advance.sh "$scratch" "file://$lab/destination")
}
publish "$first" "$digest"
publish "$second" "$digest"
published=$(git -C "$lab/destination" rev-parse tap)
publish "$first" "$digest"
publish "$second" "$digest"
if publish "$second" "$(printf 'b%.0s' {1..64})"; then exit 1; fi
[[ $(git -C "$lab/destination" rev-parse tap) == "$published" ]] || exit 1
git -C "$lab/destination" show tap:Formula/multplx.rb | grep -F "/archive/$second.tar.gz"
