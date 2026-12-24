#!/bin/sh
set -eu
# shellcheck source=scripts/anwisa/mac/pipeline-env.sh
. "@DIR@/pipeline-env.sh"
# A killed `worktree add` leaves this path registered and locked ("initializing")
# with no checkout, and prune keeps locked entries: unlock only this path's entry.
[ -e .git ] || git -C ../../.. worktree unlock "$PWD" 2>/dev/null || :
git -C ../../.. worktree prune
git -C ../../.. worktree add --detach "$PWD" origin/main

# git-path resolves the common info/exclude for linked worktrees, whose .git is a file.
# Install the exclusions before writing local settings or the instruction bridge.
exclude="$(git rev-parse --git-path info/exclude)"
mkdir -p "$(dirname "$exclude")" .claude
grep -qxF /.claude/settings.local.json "$exclude" 2>/dev/null || printf '%s\n' /.claude/settings.local.json >> "$exclude"
if [ ! -e CLAUDE.md ]; then
  grep -qxF /CLAUDE.md "$exclude" 2>/dev/null || printf '%s\n' /CLAUDE.md >> "$exclude"
  printf '%s\n' '@AGENTS.md' > CLAUDE.md
fi
cp "@DIR@/claude-settings.json" .claude/settings.local.json
