#!/bin/bash
# Prove ordering, retry and refusal with throwaway local repositories only.
set -euo pipefail
lab=$(mktemp -d "${TMPDIR:-/tmp}/multplx-publication.XXXXXXXX")
trap 'rm -rf "$lab"' EXIT
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
git init -q -b tap "$lab/tap"
echo retained > "$lab/tap/README.md"
git -C "$lab/tap" add README.md
git -C "$lab/tap" commit -qm initial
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
  (cd "$lab/project" && packaging/homebrew/formula.sh "$digest" arm64_tahoe "$2" any_skip_relocation > "$scratch/multplx.rb")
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
git -C "$lab/destination" show tap:Formula/multplx.rb | grep -F "releases/download/brew-$second"
git -C "$lab/destination" show tap:Formula/multplx.rb | grep -F "arm64_tahoe:"
if (cd "$lab/project" && packaging/homebrew/formula.sh "$digest" all "$digest" any); then exit 1; fi
if (cd "$lab/project" && packaging/homebrew/formula.sh "$digest" arm64_tahoe bad any); then exit 1; fi
git -C "$lab/destination" show tap:README.md | grep -Fx retained
