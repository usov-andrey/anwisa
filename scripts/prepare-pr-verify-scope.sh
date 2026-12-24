#!/usr/bin/env bash
# The merge checkout's first parent is the main snapshot actually tested.
set -euo pipefail
git update-ref -d refs/remotes/origin/main
if [ "$(git rev-parse --verify HEAD^2)" != "$PR_HEAD_SHA" ]; then
    echo "::error::The checked-out merge commit does not contain PR #$PR_NUMBER head $PR_HEAD_SHA"
    exit 1
fi

base_ref="$PR_BASE_REF"
if [ -z "$base_ref" ]; then
    base_ref=$(gh pr view "$PR_NUMBER" --repo "$GITHUB_REPOSITORY" --json baseRefName -q .baseRefName) || base_ref=
fi
if [ "$base_ref" = main ] && base_sha=$(git rev-parse --verify HEAD^1); then
    echo "PR #$PR_NUMBER scope uses main snapshot $base_sha and merge $(git rev-parse HEAD)"
    git update-ref refs/remotes/origin/main "$base_sha"
else
    echo "PR #$PR_NUMBER base ref $base_ref. Scope against main is unknown, so verify runs unscoped."
fi
