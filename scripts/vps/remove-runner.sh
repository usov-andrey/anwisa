#!/usr/bin/env bash
# Removes a retired GitHub Actions runner from the host: stops and disables its unit, checks that
# nothing live or referencing remains, deletes the directory. Idempotent; prints `du` before and
# the filesystem usage after. It does NOT touch the GitHub registration - delete that before or
# after with `gh api -X DELETE repos/<owner>/<repo>/actions/runners/<id>`, but only once the unit
# is stopped here (a Listener without a registration loops on restart).
#
#   ssh -o BatchMode=yes anwisa-vps1 \
#     'RUNNER_UNIT=actions.runner.<owner>-<repo>.<name>.service RUNNER_DIR=/home/rfg/actions-runner-<x> bash -s' \
#     < scripts/vps/remove-runner.sh
#
# RUNNER_UNIT  optional: unit to stop and disable (omit for a directory with no unit).
# RUNNER_DIR   required: absolute path directly under /home/rfg, named actions-runner*.
# Undo: register the runner again with scripts/vps/bootstrap-gates-runner.sh or
# scripts/vps/bootstrap-ci-runner.sh.
set -euo pipefail

unit="${RUNNER_UNIT:-}"
dir="${RUNNER_DIR:-}"
[ -n "$dir" ] || { echo "FAIL: RUNNER_DIR is required." >&2; exit 2; }
case "$dir" in
  /home/rfg/actions-runner*) ;;
  *) echo "FAIL: RUNNER_DIR must be under /home/rfg and named actions-runner*: $dir" >&2; exit 2 ;;
esac
case "$dir" in
  *..*|*' '*|*/) echo "FAIL: RUNNER_DIR has an unsafe form: $dir" >&2; exit 2 ;;
esac
if [ -n "$unit" ]; then
  case "$unit" in
    actions.runner.*.service) ;;
    *) echo "FAIL: RUNNER_UNIT must look like actions.runner.*.service: $unit" >&2; exit 2 ;;
  esac
fi

if [ -n "$unit" ]; then
  if systemctl cat "$unit" >/dev/null 2>&1; then
    echo "Stopping and disabling $unit"
    systemctl stop "$unit"
    systemctl disable "$unit"
  else
    echo "Unit $unit not present - nothing to stop."
  fi
fi

if [ ! -d "$dir" ]; then
  echo "$dir already absent - nothing to do."
  exit 0
fi

echo "du before: $(du -sh "$dir" | cut -f1)  $dir"

# The path followed by a boundary, so actions-runner-anwisa does not match actions-runner-anwisa-gates2.
dir_re="$(printf '%s' "$dir" | sed 's/[][\.*^$+?(){}|]/\\&/g')(/|[[:space:]]|\$)"

# The runner's own unit (svc.sh install writes it with ExecStart/WorkingDirectory in the
# directory) survives stop+disable; remove it with its drop-ins, but only when it points here.
if [ -n "$unit" ]; then
  frag="/etc/systemd/system/$unit"
  if [ -f "$frag" ] && grep -qE -- "$dir_re" "$frag"; then
    echo "Removing unit file $frag and its drop-ins"
    rm -f -- "$frag"
    rm -rf -- "$frag.d"
    systemctl daemon-reload
    systemctl reset-failed "$unit" 2>/dev/null || true
  fi
fi

# Any other unit still pointing at this directory.
refs="$(grep -rlE -- "$dir_re" /etc/systemd/system /run/systemd/system 2>/dev/null || true)"
if [ -n "$refs" ]; then
  echo "FAIL: units still reference $dir, not removing:" >&2
  echo "$refs" >&2
  exit 1
fi

# Any live process whose cwd or executable lives in the directory.
live=""
for p in /proc/[0-9]*; do
  pid="${p#/proc/}"
  cwd="$(readlink "$p/cwd" 2>/dev/null || true)"
  exe="$(readlink "$p/exe" 2>/dev/null || true)"
  case "$cwd" in "$dir"|"$dir"/*) live="$live $pid"; continue ;; esac
  case "$exe" in "$dir"/*) live="$live $pid" ;; esac
done
if [ -n "$live" ]; then
  echo "FAIL: live processes in $dir (pids:$live), not removing:" >&2
  ps -o pid,args -p "${live# }" >&2 || true
  exit 1
fi

rm -rf -- "$dir"
echo "Removed $dir"
echo "du after (filesystem /home/rfg): $(df -h /home/rfg | awk 'NR==2 {print $3 " used, " $4 " free"}')"
