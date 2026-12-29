#!/bin/bash
# Publish only the tested main-push archive, using a key scoped to the tap.
set -euo pipefail
[[ "$GITHUB_REPOSITORY" == KashyapTan/Multplx && "$GITHUB_EVENT_NAME" == push && "$GITHUB_REF" == refs/heads/main ]] || exit 1
umask 077
scratch=$(mktemp -d "$RUNNER_TEMP/publish.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
printf '%s\n' "${HOMEBREW_TAP_DEPLOY_KEY:?}" > "$scratch/key"
unset HOMEBREW_TAP_DEPLOY_KEY
packaging/homebrew/formula.sh "$DIGEST" "$BOTTLE_TAG" "$BOTTLE_DIGEST" "$CELLAR" > "$scratch/multplx.rb"
packaging/homebrew/cask.sh > "$scratch/multplx-app.rb"
# https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints
ssh-keyscan -t ed25519 github.com > "$scratch/known_hosts"
[[ $(ssh-keygen -lf "$scratch/known_hosts" | cut -d' ' -f2 | sort -u) == SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU ]] || exit 1
export GIT_SSH_COMMAND="ssh -F /dev/null -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$scratch/known_hosts -i $scratch/key"
packaging/homebrew/advance.sh "$scratch" git@github.com:KashyapTan/homebrew-multplx.git
