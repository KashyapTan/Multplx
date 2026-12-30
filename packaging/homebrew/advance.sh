#!/bin/bash
# Fast-forward the tap to a verified formula. Tests use a local Git remote.
set -euo pipefail
scratch=$1
remote=$2
for attempt in 1 2 3; do
  # A competing publication can win between read and push. Never force a
  # write. Re-read the winner and refuse to roll back a newer good build.
  tap="$scratch/tap-$attempt"
  git clone --quiet --depth 1 --branch tap "$remote" "$tap"
  file="$tap/Formula/multplx.rb"
  cask="$tap/Casks/multplx-app.rb"
  [[ ! -L "$tap/Formula" && ! -L "$file" && ! -L "$tap/Casks" && ! -L "$cask" ]] || exit 1
  previous=
  if [[ -e "$file" ]]; then
    previous=$(sed -n 's|^  url "https://github.com/KashyapTan/Multplx/archive/\([a-f0-9]*\)\.tar\.gz"$|\1|p' "$file")
    [[ "$previous" =~ ^[a-f0-9]{40}$ ]] || exit 1
    if [[ "$previous" == "$GITHUB_SHA" ]]; then
      cmp "$scratch/multplx.rb" "$file"
      cmp "$scratch/multplx-app.rb" "$cask"
      echo "Already published $GITHUB_SHA"
      exit 0
    fi
    git fetch --quiet origin refs/heads/main
    if git merge-base --is-ancestor "$GITHUB_SHA" "$previous"; then
      echo "Superseded by $previous"
      exit 0
    fi
    git merge-base --is-ancestor "$previous" "$GITHUB_SHA"
  fi
  if [[ -e "$cask" ]]; then
    [[ -n "$previous" && -f "$cask" ]] || exit 1
    grep -Fxq "  url \"https://raw.githubusercontent.com/KashyapTan/Multplx/$previous/macos/Packaging/Discovery.swift\"" "$cask" ||
      { echo "Unexpected existing multplx-app cask" >&2; exit 1; }
  fi
  # Update only known project templates. Retain independently edited tap docs.
  if [[ -f "$tap/README.md" && ! -L "$tap/README.md" ]]; then
    case "$(git -C "$tap" rev-parse HEAD:README.md)" in
      fc1f87cb40523b1340a25f710e747f388e4052fa|fde7bf57ec7bdc051c9640d34961c4753d06528e)
        cp packaging/homebrew/tap-readme.md.in "$tap/README.md"
        git -C "$tap" add -- README.md ;;
    esac
  fi
  mkdir -p "$tap/Formula" "$tap/Casks"
  cp "$scratch/multplx.rb" "$file"
  cp "$scratch/multplx-app.rb" "$cask"
  git -C "$tap" add -- Formula/multplx.rb Casks/multplx-app.rb
  git -C "$tap" -c user.name='github-actions[bot]' -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
    commit -m "Update Multplx to $GITHUB_SHA"
  if git -C "$tap" push origin HEAD:refs/heads/tap; then exit 0; fi
done
exit 1
