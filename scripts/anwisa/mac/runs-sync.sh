#!/bin/bash
# Publish this install's run report only when it changes. Opt in with ./runs-issue.
# Render inputs add other installs to one table (runs_sources).
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="@REPO@"
STATE="$DIR/.watchdog"
[ -s "$DIR/runs-issue" ] || exit 0
mkdir -p "$STATE"
body="$STATE/runs.md"
/usr/bin/python3 -I "$DIR/runs-report.py" "@NAME@=$DIR=$REPO"@RUNS_SOURCES@ > "$body.new" 2>>"$STATE/gh-errors.log" || exit 1
@HOOK_REPORT_PRODUCERS@
sum=$(shasum -a 256 "$body.new" | cut -d' ' -f1)
[ "$sum" = "$(cat "$STATE/runs.sha" 2>/dev/null)" ] && exit 0
if gh issue edit "$(cat "$DIR/runs-issue")" --repo "$REPO" --body-file "$body.new" >/dev/null 2>>"$STATE/gh-errors.log"; then
  mv "$body.new" "$body"
  echo "$sum" > "$STATE/runs.sha"
  date '+%Y-%m-%d %H:%M %Z' > "$STATE/runs.synced"
fi
