#!/bin/bash
# Sortie watchdog for the Mac. Runs from launchd every 10 minutes, uses no model.
# 1. Restarts the Sortie process of this directory if it is dead or its last tick is older than
#    10 minutes (at most once per 20 minutes).
# 2. Runs the enabled cleanup and reporting extras, the session temp sweep, the install update check.
# 3. Publishes check.sh output into the status issue named in ./status-issue, if any.
# Prints no secret: check.sh and start-sortie.sh never print the token.
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=scripts/anwisa/mac/pipeline-env.sh
. "$DIR/pipeline-env.sh"
REPO="@REPO@"
STATE="$DIR/.watchdog"
STATUS_ISSUE_FILE="$DIR/status-issue"   # holds the number of the status issue
mkdir -p "$STATE"
now=$(date +%s)
name=$(basename "$DIR")
log() { echo "$(date '+%d.%m %H:%M') $*" >> "$STATE/restarts.log"; }

# Implementer App token: mint before the cached one has 30 minutes left, so Sortie (mac11)
# and the sessions' gh and git always find a valid one; a failed mint is logged and published.
app=""
if [ -f "$DIR/app.json" ]; then
  app="$(python3 -B "$DIR/app-token.py" refresh 2>&1)" || log "$name: $app"
fi

out="$("$DIR/check.sh" 2>&1)"
[ -n "$app" ] && out="$(printf '%s\n%s' "$out" "$app")"

line=$(printf '%s\n' "$out" | grep "^$name: " | head -1)
reason=""
case "$line" in
  *pid=DEAD*) reason="process dead" ;;
esac
age=$(printf '%s' "$line" | sed -n 's/.*last_tick=\([0-9-]*\) min.*/\1/p')
if [ -z "$reason" ] && [ -n "$age" ] && [ "$age" -gt 10 ]; then reason="last tick $age min ago"; fi
if [ -z "$reason" ] && printf '%s' "$line" | grep -q 'last_tick=never'; then reason="no tick yet"; fi
if [ -n "$reason" ]; then
  last=$(cat "$STATE/last-restart" 2>/dev/null || echo 0)
  if [ $(( now - last )) -lt 1200 ]; then
    log "$name: $reason, restart skipped (one restart per 20 min)"
  else
    echo "$now" > "$STATE/last-restart"
    result=$("$DIR/start-sortie.sh" restart 2>&1 | tail -1)
    log "$name: $reason -> $result"
  fi
fi

@HOOK_WATCHDOG@
# Session temp roots a killed session left behind: older than 24 h and held by no process.
python3 -B "$DIR/session-tmp.py" sweep >> "$STATE/restarts.log" 2>&1
[ -x "$DIR/watchdog-extra.sh" ] && "$DIR/watchdog-extra.sh" >> "$STATE/restarts.log" 2>&1

# Install update: an hourly read-only check that reports a newer green anwisa main in the status
# line. It never starts an update; only the operator does, with anwisa-update --version <sha|latest>.
python3 -B "$DIR/install-update.py" --state "$STATE/install-update" --check >> "$STATE/restarts.log" 2>&1

# Recover once, on self-hosted jobs only; persist across restarts and report stuck PRs.
python3 -B "$DIR/ci-recovery.py" --repo "$REPO" --state "$STATE/ci-recovery" >> "$STATE/restarts.log" 2>&1

body="$STATE/status.md"
{
  echo "Auto-updated every 10 minutes by \`$name/watchdog.sh\` on the owner's Mac (launchd). Read-only for everyone else; do not comment here."
  echo
  echo "updated: $(date '+%Y-%m-%d %H:%M %Z')"
  echo
  echo '```'
  printf '%s\n' "$out"
  [ -f "$STATE/ci-recovery/status" ] && cat "$STATE/ci-recovery/status"
  echo '```'
  echo
  echo "Watchdog restarts (last 10):"
  echo '```'
  tail -10 "$STATE/restarts.log" 2>/dev/null || echo "none"
  echo '```'
} > "$body"

if [ -s "$STATUS_ISSUE_FILE" ]; then
  gh issue edit "$(cat "$STATUS_ISSUE_FILE")" --repo "$REPO" --body-file "$body" >/dev/null 2>>"$STATE/gh-errors.log"
fi
