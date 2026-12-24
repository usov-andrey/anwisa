#!/bin/sh
set -e
# shellcheck source=scripts/anwisa/mac/pipeline-env.sh
. "@DIR@/pipeline-env.sh"
# shellcheck source=scripts/anwisa/mac/hooks/app-gh-env.sh
. "@DIR@/hooks/app-gh-env.sh"
# Admission: a session waits with a setup hold while an install run replaces the install.
python3 -B @DIR@/install-update.py --state @DIR@/.watchdog/install-update --admit
# Any later hold or failure starts no session: withdraw the admission on a non-zero exit.
withdraw_admission_on_failure() {
  code=$?
  [ "$code" -eq 0 ] || python3 -B @DIR@/install-update.py --state @DIR@/.watchdog/install-update --withdraw || :
  exit "$code"
}
trap withdraw_admission_on_failure EXIT
# Pin, clone cleanliness and rendered-install drift are controller-owned setup holds.
python3 -B @DIR@/install-drift.py --validate-setup
# mac4 treats readiness exit 75 as a setup hold, without a failed-run charge.
python3 -B @DIR@/review-ready.py
if [ ! -e .git ]; then
  # A killed `worktree add` leaves this path registered and locked ("initializing")
  # with no checkout, and prune keeps locked entries: unlock only this path's entry.
  git -C ../../.. worktree unlock "$PWD" 2>/dev/null || :
  git -C ../../.. worktree prune
  tmp="$(mktemp -d)"
  if [ -d .sortie ]; then mv .sortie "$tmp/"; fi
  git -C ../../.. worktree add --detach "$PWD" origin/main
  if [ -d "$tmp/.sortie" ]; then mv "$tmp/.sortie" .; fi
fi
abort_interrupted_operation() {
  # Linked worktrees keep this state outside their .git file. A rebase may
  # also have CHERRY_PICK_HEAD and a detached, partially rewritten HEAD.
  rebase_merge=$(git rev-parse --git-path rebase-merge)
  rebase_apply=$(git rev-parse --git-path rebase-apply)
  tip=HEAD
  if [ -d "$rebase_merge" ] || [ -d "$rebase_apply" ]; then
    operation=rebase
    rebase_state=$rebase_merge
    [ -d "$rebase_state" ] || rebase_state=$rebase_apply
    tip=$(cat "$rebase_state/orig-head" 2>/dev/null) || tip=
  elif [ -e "$(git rev-parse --git-path MERGE_HEAD)" ]; then
    operation=merge
  elif [ -e "$(git rev-parse --git-path CHERRY_PICK_HEAD)" ]; then
    operation=cherry-pick
  else
    return 0
  fi

  # Use the refs already recorded in the checkout. Abort only if both the
  # pre-operation tip and any local issue branch are reachable from the baseline.
  issue_branch="feature/issue-${SORTIE_ISSUE_IDENTIFIER}"
  baseline="refs/remotes/origin/$issue_branch"
  if ! git show-ref --verify --quiet "$baseline"; then
    baseline=refs/remotes/origin/main
  fi
  local_branch="refs/heads/$issue_branch"
  if [ -z "$tip" ] || ! git merge-base --is-ancestor "$tip" "$baseline" ||
    { git show-ref --verify --quiet "$local_branch" &&
      ! git merge-base --is-ancestor "$local_branch" "$baseline"; }; then
    printf 'before_run: interrupted %s left intact because local-only commits exist or ancestry against %s could not be verified.\n' \
      "$operation" "$baseline" >&2
    return 1
  fi
  if ! git "$operation" --abort; then
    printf 'before_run: could not abort interrupted %s.\n' "$operation" >&2
    return 1
  fi
  printf 'before_run: aborted interrupted %s.\n' "$operation"
}
abort_interrupted_operation
# A resumed worktree may still have the previous generated Claude settings.
if git check-ignore -q .claude/settings.local.json; then
  /usr/bin/python3 -I "@DIR@/process-stop-guard.py" --refresh-workspace-settings
fi
git fetch origin main
# The sibling anwisa clone is controller-pinned; never fetch or advance it here.
if git rev-parse --verify --quiet "feature/issue-${SORTIE_ISSUE_IDENTIFIER}" >/dev/null; then
  git checkout "feature/issue-${SORTIE_ISSUE_IDENTIFIER}"
elif git rev-parse --verify --quiet "origin/feature/issue-${SORTIE_ISSUE_IDENTIFIER}" >/dev/null || git fetch origin "feature/issue-${SORTIE_ISSUE_IDENTIFIER}:refs/remotes/origin/feature/issue-${SORTIE_ISSUE_IDENTIFIER}" 2>/dev/null; then
  git checkout -B "feature/issue-${SORTIE_ISSUE_IDENTIFIER}" "origin/feature/issue-${SORTIE_ISSUE_IDENTIFIER}"
else
  git checkout -B "feature/issue-${SORTIE_ISSUE_IDENTIFIER}" origin/main
fi
@HOOK_SETUP_ADMISSION@
