#!/bin/bash
# Health line of the Sortie process of this directory. Read-only; prints no secret.
# The first line starts with "<dir name>:", which watchdog.sh reads.
DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="@REPO@"
LABEL="@LABEL@"
now=$(date +%s)
name=$(basename "$DIR")
pid=$(pgrep -f "$DIR/bin/sortie --log-format json .*$DIR/WORKFLOW.md" | head -1)
last=$(grep '"msg":"tick completed"' "$DIR/sortie.log" 2>/dev/null | tail -1 | grep -o '"time":"[^"]*"' | cut -d'"' -f4)
age="never"
if [ -n "$last" ]; then
  # log time is local with an offset (2026-10-22T13:33:04.33915+07:00): drop fraction, keep zone
  zone=$(printf '%s' "$last" | grep -o '[+-][0-9][0-9]:[0-9][0-9]$' | tr -d ':')
  ts=$(date -j -f '%Y-%m-%dT%H:%M:%S%z' "${last%%.*}${zone:-+0000}" +%s 2>/dev/null)
  [ -n "$ts" ] && age="$(( (now - ts) / 60 )) min"
fi
errs=$(grep -c '"level":"ERROR"' "$DIR/sortie.log" 2>/dev/null)
echo "$name: pid=${pid:-DEAD} last_tick=$age errors_total=${errs:-0}"
python3 -B "$DIR/sign-sortie.py" --check "$DIR/bin/sortie"
python3 -B "$DIR/install-drift.py"
python3 -B "$DIR/install-drift.py" --owner-inputs
[ -f "$DIR/.watchdog/install-update/status" ] && cat "$DIR/.watchdog/install-update/status"
python3 -B "$DIR/permissions.py" --recheck
[ -f "$DIR/.watchdog/ci-recovery/status" ] && cat "$DIR/.watchdog/ci-recovery/status"
@AGENT_INDEPENDENCE_WARNING@
grep '"level":"ERROR"' "$DIR/sortie.log" 2>/dev/null | tail -2 | grep -o '"msg":"[^"]*"\|"error":"[^"]\{0,160\}' | paste -sd' ' -
# One line per state under its written name; the numbers cover both names of the 3.1 rename.
for l in "@ACTIVE_LABEL@ @ACTIVE_LABEL_ALT@" "$LABEL:stage-review" "@HANDOFF_LABEL@ @HANDOFF_LABEL_ALT@" "@STUCK_LABEL@ @STUCK_LABEL_ALT@"; do
  printf '%s: ' "${l%% *}"
  numbers=$(for name in $l; do
    gh issue list --repo "$REPO" --state open --label "$name" --json number --jq '.[].number'
  done | sort -nu | paste -sd' ' -)
  echo "$numbers"
done
since=$(date -u -v-1H +%Y-%m-%dT%H:%M:%SZ)
printf 'merged last hour: '
gh pr list --repo "$REPO" --state merged --search "merged:>=$since" --json number,title --jq '[.[]|"#\(.number) \(.title)"]|join("; ")'
df -h "$HOME" | tail -1 | awk '{print "disk free: " $4}'
latest=$(find "$HOME/.codex/sessions" -name 'rollout-*.jsonl' -mmin -180 -print0 2>/dev/null | xargs -0 ls -t 2>/dev/null | head -1)
if [ -n "$latest" ]; then
  grep -o '"primary":{[^}]*}' "$latest" | tail -1 | grep -o '"used_percent":[0-9.]*\|"resets_at":[0-9]*' | paste -sd' ' - | sed 's/^/codex weekly: /'
fi
# The main-branch workflow named in ./main-workflow (for example verify-main.yml), for the current
# main head only: never a run of an older commit, and an
# absent run or a failed request is printed as such, not as success.
if [ -s "$DIR/main-workflow" ]; then
  wf=$(cat "$DIR/main-workflow")
  if main_sha=$(gh api "repos/$REPO/commits/main" --jq .sha 2>/dev/null) && [ -n "$main_sha" ]; then
    if run=$(gh api "repos/$REPO/actions/workflows/$wf/runs?head_sha=$main_sha&per_page=20" \
        --jq '.workflow_runs | sort_by(.created_at) | last // empty | "status=\(.status) conclusion=\(.conclusion // "none") head_sha=\(.head_sha) attempt=\(.run_attempt) updated=\(.updated_at) url=\(.html_url)"' 2>/dev/null); then
      if [ -n "$run" ]; then
        echo "main $wf: $run"
      else
        echo "main $wf: status=no_run_yet conclusion=none head_sha=$main_sha (no run for this commit yet)"
      fi
    else
      echo "main $wf: status=error conclusion=unknown head_sha=$main_sha (runs request failed)"
    fi
  else
    echo "main $wf: status=error conclusion=unknown (main head request failed)"
  fi
fi
# Repository-specific lines (for example, how many desktop tools the sessions keep open).
[ -x "$DIR/check-extra.sh" ] && "$DIR/check-extra.sh"
exit 0
