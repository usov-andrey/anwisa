#!/bin/sh
# Reaction triage for the one-process Sortie template (one process per repository,
# the review is a stage of the same issue).
#
# Sortie runs this before a CI-failure, review-comments or merge-conflict continuation. Such a
# continuation would run on the rule of the run that registered the reaction - the review rule -
# so the fix must not go there. Instead this script hands the issue back to the implementer:
# it puts the active label back and removes the review stage and handoff labels. The next poll
# dispatches the `implement` rule, whose prompt fixes reviews, checks and conflicts of the open PR
# and hops to the review again. Answers:
#   handled   - the issue is back with the implementer, handed to a decision task (in the
#               supplier repository: to the owner, by a decision request on the PR), or closed;
#   escalate  - the issue is marked @STUCK_LABEL@: no more sessions until someone decides.
# Any failure exits non-zero; Sortie then falls back to dispatch-agent, and the review prompt's
# reaction branch parks the issue (blocked) instead of fixing code.
#
# Runs in Sortie's hook environment (PATH, HOME and SORTIE_* only). Prints no token.
set -eu
# shellcheck source=scripts/anwisa/mac/pipeline-env.sh
. "@DIR@/pipeline-env.sh"
if [ ! -f "@DIR@/app.json" ] && [ "${SORTIE_GH_TOKEN_FILE:-}" != "@DIR@/.app-token/token.json" ]; then
  export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
fi
export GH_TOKEN="${SORTIE_GH_TOKEN:-}"
[ -n "$GH_TOKEN" ] || unset GH_TOKEN
# shellcheck source=scripts/anwisa/mac/hooks/app-gh-env.sh
. "@DIR@/hooks/app-gh-env.sh"

REPO="@REPO@"
# 3.1 label rename: read both names of each state, write the receipt's label set.
ACTIVE="@ACTIVE_LABEL@"
ACTIVE_ALT="@ACTIVE_LABEL_ALT@"
STAGE="@LABEL@:stage-review"
HANDOFF="@HANDOFF_LABEL@"
HANDOFF_ALT="@HANDOFF_LABEL_ALT@"
STUCK="@STUCK_LABEL@"
STUCK_ALT="@STUCK_LABEL_ALT@"
DECIDE="@LABEL@:decide"
# The supplier repository, named by the controller-pinned anwisa clone, accepts no automatically
# filed issues (ADR-014): there no decision issue is opened. The decision request goes to the PR
# as a comment, part of the work on it, and the owner decides. Compared as owner/name in lower case.
repo_key() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -e 's#^[[:space:]]*##' -e 's#[[:space:]]*$##' \
    -e 's#^[a-z][a-z0-9+.-]*://##' -e 's#^[^@/:]*@##' -e 's#^www\.##' -e 's#^github\.com[:/]##' \
    -e 's#/*$##' -e 's#\.git$##' -e 's#/*$##'
}
supplier="$(jq -r '.anwisaRepo // empty' "@DIR@/anwisa/.anwisa/factory.json" 2>/dev/null || true)"
supplier_install=""
if [ -n "$supplier" ] && [ "$(repo_key "$supplier")" = "$(repo_key "$REPO")" ]; then supplier_install=1; fi
# Only these accounts' reviews and decision lines count; a stranger's text cannot add or reset rounds.
TRUSTED='@TRUSTED_AUTHORS_JSON@'
n="${SORTIE_ISSUE_IDENTIFIER:?}"
result="${SORTIE_REACTION_RESULT:?}"
input="${SORTIE_REACTION_INPUT:?}"

# Keep `gh api --paginate --slurp` pages by trusted authors, in the same pages-of-items shape.
trusted_only() {
  jq -c --argjson trusted "$TRUSTED" '($trusted | map(ascii_downcase)) as $ok
    | [[.[][] | select((.user.login // "" | ascii_downcase) as $a | any($ok[]; . == $a))]]'
}

answer() {
  printf '{"disposition":"%s"}\n' "$1" > "$result"
  echo "reaction-triage: issue $n kind ${SORTIE_REACTION_KIND:-?}: $1${2:+ ($2)}"
  exit 0
}

info="$(gh issue view "$n" --repo "$REPO" --json state,labels --jq '[.state] + [.labels[].name] | join("\n")')"
state="$(printf '%s\n' "$info" | head -1)"
labels="$(printf '%s\n' "$info" | tail -n +2)"
has() { printf '%s\n' "$labels" | grep -qxF "$1"; }

[ "$state" = "OPEN" ] || answer handled "issue is $state"

# Review subjects are comment arrays and do not carry a PR number. Resolve them by the
# established issue branch; CI and conflict subjects carry subject.pr_number.
pr="$(jq -r 'if (.subject | type) == "object" then .subject.pr_number // empty else empty end' "$input")"
if [ -z "$pr" ] && [ "${SORTIE_REACTION_KIND:-}" = review ]; then
  pr="$(gh pr list --repo "$REPO" --state open --head "feature/issue-$n" --json number --jq '.[0].number // empty')"
fi

# Every reaction can return an issue to the implementer, even below reserve.
# Hold the same lock for that route and decision publication.
if [ -n "$pr" ]; then
  # Serialize all reaction kinds for the same PR. shlock reclaims a lock when its recorded
  # process is gone, so an interrupted hook does not strand it.
  lock_repo="$(printf '%s' "$REPO" | tr '/:' '__')"
  lock_file="${TMPDIR:-/tmp}/sortie-reaction-triage-$lock_repo-$pr.lock"
  while ! shlock -f "$lock_file" -p "$$"; do sleep 1; done
  # shellcheck disable=SC2317,SC2329 # Invoked by EXIT; versions disagree on the warning code.
  release_lock() {
    # INN shlock pads its text PID with spaces; macOS shlock does not.
    lock_owner="$(awk 'NR == 1 {print $1}' "$lock_file" 2>/dev/null || true)"
    if [ "$lock_owner" = "$$" ]; then rm -f "$lock_file"; fi
  }
  trap release_lock EXIT
  trap 'exit 1' HUP INT TERM

  # The first snapshot may predate a competing hook's handoff. Route only from
  # labels observed after acquiring the lock, including closed/stuck ownership.
  info="$(gh issue view "$n" --repo "$REPO" --json state,labels --jq '[.state] + [.labels[].name] | join("\n")')"
  state="$(printf '%s\n' "$info" | head -1)"
  labels="$(printf '%s\n' "$info" | tail -n +2)"
  [ "$state" = "OPEN" ] || answer handled "issue is $state"
fi

# An issue that is with the implementer (no review stage, no handoff label) is left exactly as
# it is: the implementer owns CI failures and conflicts on its own branch and fixes them in its
# next session, while a decision task would start a second session on the same issue and could
# stop the one already working. A decision task is therefore never opened for an issue that is
# with the implementer. While the issue is in review or handoff, every reaction kind counts the
# rejected rounds: a CHANGES_REQUESTED verdict also turns the review-required check red, and the
# CI reaction for that check can reach this hook before the review reaction does. If it handed
# the issue back first, the review reaction would find it with the implementer and never count.
for label in "$STUCK" "$STUCK_ALT"; do
  if has "$label"; then answer escalate "marked $label"; fi
done
in_review=""
if has "$STAGE" || has "$HANDOFF" || has "$HANDOFF_ALT"; then in_review=1; fi
# With no review labels, only an existing unpublished decision on an issue with
# no active label may need completing (a hook stopped after removing labels).
# An active implementer keeps ownership even if an unpublished decision remains.

# Session reserve: Sortie counts real sessions, including reviews and agent failures,
# against agent.max_sessions. Workspace-preparation failures before agent work, credential
# probes that did not verify or met a provider usage limit, and runs that Sortie recorded as
# usage_limited do not count.
# An implementer session that would leave fewer than two for the review and its decision is not started;
# the decision task is opened now instead. Finished work needs one session for the independent
# review and one for the decision on it; without that reserve it would sit behind the session
# ceiling with no session left to review or decide it. Limits are not raised.
install_dir="$(cd "$(dirname "$0")/.." && pwd)"
max_sessions="$(awk '/^  max_sessions:/ {print $2; exit}' "$install_dir/WORKFLOW.md")"
# Keep this predicate identical to sessionBudgetRow in sortie-session-budget.patch.
used="$(sqlite3 -readonly "$install_dir/sortie.db" "select count(*) from run_history where issue_id = '$n' and status <> 'usage_limited' and not (
  status = 'failed' and turns_completed = 0 and ((
    coalesce(error, '') glob 'workspace preparation: *'
    and unaccounted_turns = 0
    and input_tokens = 0 and output_tokens = 0 and total_tokens = 0
    and cache_read_tokens = 0 and cache_write_tokens = 0
  ) or coalesce(error, '') glob 'agent session start: agent: credential_unverified: *'
    or coalesce(error, '') glob 'agent session start: agent: usage_limit: *')
)" 2>/dev/null || echo 0)"
reserve=""
case "$max_sessions:$used" in
  *[!0-9:]*|:*|*:) ;;
  *) [ "$((max_sessions - used - 1))" -lt 2 ] && reserve=1 ;;
esac

if [ -n "$pr" ] && { [ "${SORTIE_REACTION_KIND:-}" = review ] || [ -n "$reserve" ] || [ -n "$in_review" ]; }; then
  marker="decide-pr: $REPO#$pr"
  find_decision() {
    if ! issues="$(gh issue list --repo "$REPO" --state open --limit 1000 --json number,body,labels)"; then
      echo "reaction-triage: failed to list decision issues for $marker" >&2
      return 1
    fi
    printf '%s\n' "$issues" | jq -c --arg marker "$marker" \
      '[.[] | select((.body // "") | split("\n") | any(. == $marker))] | .[0] // empty'
  }
  if ! existing="$(find_decision)"; then exit 1; fi
  decision_n=""
  if [ -n "$existing" ]; then
    decision_n="$(printf '%s\n' "$existing" | jq -r '.number')"
    decision_published="$(printf '%s\n' "$existing" | jq -r --arg active "$ACTIVE" --arg alt "$ACTIVE_ALT" --arg decide "$DECIDE" \
      '([.labels[].name] | index($active) != null or index($alt) != null) and ([.labels[].name] | index($decide) != null)')"
    if [ "$decision_published" = true ]; then
      answer handled "decision issue #$decision_n already handed off"
    fi
  fi
  if [ -z "$in_review" ] && { has "$ACTIVE" || has "$ACTIVE_ALT" || [ -z "$decision_n" ]; }; then
    answer handled "not in review or handoff, left as is"
  fi

  # Every history read must succeed before it is parsed: a failed read would look like no earlier
  # decision and reopen one on rounds it already settled. Exit before any label or task changes.
  read_trusted() {
    pages="$(gh api --paginate --slurp "$1")" || return 1
    printf '%s\n' "$pages" | trusted_only
  }
  if ! reviews="$(read_trusted "repos/$REPO/pulls/$pr/reviews?per_page=100")"; then
    echo "reaction-triage: failed to read reviews of PR #$pr" >&2; exit 1
  fi
  if ! pr_comments="$(read_trusted "repos/$REPO/issues/$pr/comments?per_page=100")"; then
    echo "reaction-triage: failed to read comments of PR #$pr" >&2; exit 1
  fi
  if ! issue_comments="$(read_trusted "repos/$REPO/issues/$n/comments?per_page=100")"; then
    echo "reaction-triage: failed to read comments of issue #$n" >&2; exit 1
  fi
  if ! closed="$(gh issue list --repo "$REPO" --state closed --label "$DECIDE" --limit 300 --json body,closedAt)"; then
    echo "reaction-triage: failed to list closed decision issues for $marker" >&2; exit 1
  fi
  # Count only the rejections after the latest decision: the later of the last `decide-decision:` line
  # on the PR or the issue and the close of the last decision task for this PR (a decision task closed
  # before it wrote its line still resets the count).
  last_line="$(printf '%s\n%s\n' "$pr_comments" "$issue_comments" | jq -rs \
    '[.[][][] | select((.body // "") | split("\n") | any(startswith("decide-decision:"))) | .created_at] | max // ""')"
  last_close="$(printf '%s\n' "$closed" | jq -r --arg marker "$marker" \
    '[.[] | select((.body // "") | split("\n") | any(. == $marker)) | .closedAt] | max // ""')"
  since="$(printf '%s\n%s\n' "$last_line" "$last_close" | sort | tail -1)"
  # One rejection rule for the count and the latest verdict. A verdict is a stamped body or a
  # trusted APPROVED review; an approval body need not carry a stamp.
  verdicts='def rejects: (.body // "") | startswith("verdict: CHANGES_REQUESTED");
    def verdict: rejects or ((.body // "") | startswith("verdict: ")) or .state == "APPROVED";'
  rounds="$(printf '%s\n' "$reviews" | jq --arg since "$since" "$verdicts"' [.[][] | select(rejects) | select((.submitted_at // "") > $since)] | length')"
  # A CI failure or a conflict after an approval is the implementer's to fix, not a decision:
  # outside the review reaction the rounds trigger one only while the latest verdict rejects the PR.
  # The decision body still reports the real count.
  trigger="$rounds"
  if [ "${SORTIE_REACTION_KIND:-}" != review ]; then
    latest_rejects="$(printf '%s\n' "$reviews" | jq -r "$verdicts"' [.[][] | select(verdict)] | sort_by(.submitted_at // "") | last | if . == null then false else rejects end')"
    [ "$latest_rejects" = true ] || trigger=0
  fi
  if [ "$trigger" -ge 3 ] || [ -n "$reserve" ] || [ -n "$decision_n" ]; then
    latest="$(printf '%s\n' "$reviews" | jq -r '[.[][] | select((.body // "") | startswith("verdict: "))] | last | .html_url // empty')"
    [ -n "$latest" ] || latest="https://github.com/$REPO/pull/$pr#reviews"
@HOOK_PROMPT_TRIAGE_VALUE@
    body="$(cat <<EOF
Decision needed for [$REPO#$n](https://github.com/$REPO/issues/$n) and [PR #$pr](https://github.com/$REPO/pull/$pr).

Rejected review rounds since the last decision${since:+ ($since)}: $rounds.

Sessions of the original issue: $used of $max_sessions${reserve:+. Another implementer session would leave fewer than two for the review and this decision, so the decision is opened early (session reserve). Sortie stops the issue at the limit and limits are not raised: \`return\` only with a change that fits the sessions left, otherwise \`split\` or \`close-pr\`}.

Latest verdict: $latest

Choose exactly one outcome after reading the original issue, the complete PR diff, every review, and current CI:

- \`return\`: narrow or clarify the original acceptance criteria with reasons, retain every owner-required item, instruct the implementer, and return the original issue to \`$ACTIVE\`.
- \`split\`: record which criteria this PR meets, return the original issue to \`$ACTIVE\`, then create the rest with \`python3 @DIR@/queue-child.py --parent $n --kind remainder --title TITLE --body-file FILE\` so the implementer trims the PR body to the completed part. In the supplier repository (anwisa itself) no child is filed: list the unmet criteria in the \`Risks and what is left\` section of the PR body under the heading \`Unmet criteria for the owner\`, for the owner to decide.
- \`close-pr\`: close the PR with the reason; either return the original issue to \`$ACTIVE\` for a fresh attempt or leave it out of the queue with the reason.
- \`wait #N\`: add a native blocked-by relation from the original issue to open issue #N, then return the original issue to \`$ACTIVE\`.
@HOOK_PROMPT_TRIAGE@

Post the decision on the original issue and PR. End each comment with exactly one line: \`decide-decision: return\`, \`decide-decision: split\`, \`decide-decision: close-pr\`, or \`decide-decision: wait #N\`. Remove \`$STUCK\` from the original issue if present. Do not write code, push, approve, or merge. Then write \`no-change-needed\` to \`.sortie/status\` and end; close this decision issue with the \`@DONE_LABEL@\` label first if Sortie does not do so.

$marker
EOF
)"
    if [ -z "$decision_n" ] && [ -n "$supplier_install" ]; then
      # The supplier accepts no automatically filed issues (ADR-014): the same request is a
      # comment on the PR, and the original issue leaves the queue until the owner decides.
      # A retry finds the request of this round by its marker line: newer than the last decision
      # and than the latest rejection, so a later rejected round asks again.
      note="This repository accepts no automatically filed issues (ADR-014), so no decision issue is opened: this request is posted on the PR, the owner decides here, and the original issue stays out of the queue until then. The steps below about the decision issue and \`.sortie/status\` do not apply. End the decision comment with the \`decide-decision:\` line described below, so later review rounds count from it. For \`split\` no child issue is filed: the unmet criteria go into the \`Risks and what is left\` section of this PR body under the heading \`Unmet criteria for the owner\`."
      request="$(printf '%s\n\n%s' "$note" "$body")"
      if ! raw_pr_comments="$(gh api --paginate --slurp "repos/$REPO/issues/$pr/comments?per_page=100")"; then
        echo "reaction-triage: failed to read comments of PR #$pr" >&2; exit 1
      fi
      last_reject="$(printf '%s\n' "$reviews" | jq -r "$verdicts"' [.[][] | select(rejects) | .submitted_at // ""] | max // ""')"
      # Only a request by a trusted account or an App counts: a stranger's marker line cannot suppress it.
      requested="$(printf '%s\n' "$raw_pr_comments" | jq -r --argjson trusted "$TRUSTED" --arg marker "$marker" \
        --arg since "$since" --arg after "$last_reject" \
        '($trusted | map(ascii_downcase)) as $ok
        | [.[][] | select(.user.type == "Bot" or ((.user.login // "" | ascii_downcase) as $a | any($ok[]; . == $a)))
          | select((.body // "") | split("\n") | any(. == $marker))
          | select((.created_at // "") > $since and (.created_at // "") > $after)] | length')"
      if [ "$requested" = 0 ]; then
        gh pr comment "$pr" --repo "$REPO" --body "$request" > /dev/null
      fi
      # As below: remove only the labels the issue has now.
      info="$(gh issue view "$n" --repo "$REPO" --json state,labels --jq '[.state] + [.labels[].name] | join("\n")')"
      state="$(printf '%s\n' "$info" | head -1)"
      labels="$(printf '%s\n' "$info" | tail -n +2)"
      [ "$state" = OPEN ] || answer handled "issue is $state; decision requested on PR #$pr"
      set --
      for label in "$ACTIVE" "$ACTIVE_ALT" "$STAGE" "$HANDOFF" "$HANDOFF_ALT"; do
        if has "$label"; then set -- "$@" --remove-label "$label"; fi
      done
      if [ "$#" -gt 0 ]; then gh issue edit "$n" --repo "$REPO" "$@" > /dev/null; fi
      answer handled "decision requested on PR #$pr for the owner after $rounds rejected rounds; the supplier gets no decision issue"
    fi
    if [ -z "$decision_n" ]; then
      # Create without either dispatch label. A retry can find this unpublished issue by marker.
      source="$(gh api "repos/$REPO/issues/$n")" || exit 1
      milestone="$(printf '%s\n' "$source" | python3 -B @DIR@/issue_milestone.py --repo "$REPO")" || exit 1
      set --
      if [ -n "$milestone" ]; then set -- --milestone "$milestone"; fi
      gh issue create --repo "$REPO" --title "Decide PR #$pr (task #$n)" --body "$body" "$@" > /dev/null
      if ! existing="$(find_decision)"; then exit 1; fi
      decision_n="$(printf '%s\n' "$existing" | jq -r '.number')"
      case "$decision_n" in
        ''|null|*[!0-9]*) echo "reaction-triage: created decision issue for $marker but could not resolve its number" >&2; exit 1 ;;
      esac
    fi
    # Metadata labels are optional. A target repository may lack any of them, so add each
    # one separately and never let a missing label stop the hand-off.
    for label in type:task area:core; do
      if ! printf '%s\n' "$existing" | jq -e --arg l "$label" 'any(.labels[]?; .name == $l)' > /dev/null; then
        gh issue edit "$decision_n" --repo "$REPO" --add-label "$label" > /dev/null \
          || echo "reaction-triage: optional label $label not added to decision issue #$decision_n" >&2
      fi
    done

    # Remove only labels that are currently present. The decision is not dispatchable yet,
    # so it cannot restore the original queue label while this hand-off is being completed.
    info="$(gh issue view "$n" --repo "$REPO" --json state,labels --jq '[.state] + [.labels[].name] | join("\n")')"
    state="$(printf '%s\n' "$info" | head -1)"
    labels="$(printf '%s\n' "$info" | tail -n +2)"
    [ "$state" = OPEN ] || answer handled "issue is $state; decision issue #$decision_n is unpublished"
    set --
    for label in "$ACTIVE" "$ACTIVE_ALT" "$STAGE" "$HANDOFF" "$HANDOFF_ALT"; do
      if has "$label"; then set -- "$@" --remove-label "$label"; fi
    done
    if [ "$#" -gt 0 ]; then gh issue edit "$n" --repo "$REPO" "$@" > /dev/null; fi
    gh issue edit "$decision_n" --repo "$REPO" --add-label "$ACTIVE,$DECIDE" > /dev/null
    answer handled "decision issue opened for PR #$pr after $rounds rejected rounds${reserve:+, session reserve $used of $max_sessions}"
  fi
fi

[ -n "$in_review" ] || answer handled "not in review or handoff, left as is"
set -- --add-label "$ACTIVE"
for label in "$STAGE" "$HANDOFF" "$HANDOFF_ALT"; do
  if has "$label"; then set -- "$@" --remove-label "$label"; fi
done
gh issue edit "$n" --repo "$REPO" "$@" > /dev/null
answer handled "handed back to the implementer"
