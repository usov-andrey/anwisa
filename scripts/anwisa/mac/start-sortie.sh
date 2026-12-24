#!/bin/bash
# Start, restart or stop the Sortie process of this directory (one process per repository).
#   start-sortie.sh [start|restart|stop]   (default: start)
# start leaves a running process alone; restart stops it first. The process is found by its
# WORKFLOW path. The GitHub token goes only into the child's environment and is never printed.
# own-process.py makes Sortie its own responsible process for macOS privacy permissions; without
# it they are checked against the app whose shell runs this script.
set -u

DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=scripts/anwisa/mac/pipeline-env.sh
. "$DIR/pipeline-env.sh"
BIN="$DIR/bin/sortie"
# Agents start through the session-bin shims: each runs with its own TMPDIR (session-tmp.py).
export PATH="$DIR/session-bin:$PATH"
name="$(basename "$DIR")"
action="${1:-start}"

# A Sortie process started from an agent's command dies with that command, so an
# agent's restart leaves the repository without Sortie until the watchdog notices (this
# happened three times). Agents never start, restart or stop Sortie; the watchdog
# restarts a dead process within 10 minutes, and WORKFLOW.md and hooks reload without a restart.
if [ -n "${SORTIE_ISSUE_ID:-}" ] || [ -n "${SORTIE_WORKSPACE:-}" ]; then
  echo "$name: refused inside a Sortie agent session; Sortie reloads WORKFLOW.md and hooks by itself, and the watchdog restarts a dead process" >&2
  exit 3
fi

find_pids() {
  pgrep -f "$BIN --log-format json .*$DIR/WORKFLOW.md" || true
}

stop_it() {
  local pids pid
  pids="$(find_pids)"
  if [ -z "$pids" ]; then
    echo "$name: not running"
    return
  fi
  for pid in $pids; do
    pkill -TERM -P "$pid" 2>/dev/null
    kill -TERM "$pid" 2>/dev/null
  done
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    [ -z "$(find_pids)" ] && break
    sleep 1
  done
  for pid in $(find_pids); do
    pkill -KILL -P "$pid" 2>/dev/null
    kill -KILL "$pid" 2>/dev/null
  done
  echo "$name: stopped ($pids)"
}

start_it() {
  local pids token pid status
  pids="$(find_pids)"
  if [ -n "$pids" ]; then
    echo "$name: already running ($pids)"
    return
  fi
  cd "$DIR" || return 1
  if [ -f "$DIR/app.json" ]; then
    # Implementer GitHub App: app-token.py puts the token in Sortie's environment and
    # cache file, and the gh shim and git credential helper on its PATH; nothing is printed.
    if ! status="$(python3 -B "$DIR/app-token.py" refresh)"; then
      echo "$name: $status, not started" >&2
      return 1
    fi
    nohup python3 -B "$DIR/app-token.py" exec --sortie -- python3 -B "$DIR/own-process.py" \
      "$BIN" --log-format json --log-level info "$DIR/WORKFLOW.md" >> "$DIR/sortie.log" 2>&1 < /dev/null &
    pid=$!
  else
    # Without an App (installs for outside users) Sortie runs on the plain gh token.
    token="$(gh auth token 2>/dev/null)"
    if [ -z "$token" ]; then
      echo "$name: gh auth token is empty, not started" >&2
      return 1
    fi
    SORTIE_GH_TOKEN="$token" nohup python3 -B "$DIR/own-process.py" \
      "$BIN" --log-format json --log-level info "$DIR/WORKFLOW.md" >> "$DIR/sortie.log" 2>&1 < /dev/null &
    pid=$!
    unset token
  fi
  sleep 3
  if kill -0 "$pid" 2>/dev/null; then
    echo "$name: started (pid $pid)"
    nohup caffeinate -dimsu -w "$pid" >/dev/null 2>&1 &
  else
    echo "$name: exited right after start, see $DIR/sortie.log" >&2
    return 1
  fi
}

case "$action" in
  start) start_it ;;
  restart) stop_it; start_it ;;
  stop) stop_it ;;
  *) echo "usage: $0 [start|restart|stop]" >&2; exit 2 ;;
esac
