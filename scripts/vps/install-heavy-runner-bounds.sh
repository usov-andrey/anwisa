#!/usr/bin/env bash
# Resource bounds for the runner units of a CI host whose jobs are heavy: a full suite that
# runs for 10-50 minutes and keeps every core busy. Unbounded, three such jobs at once on a
# 4-core host leave almost no idle CPU, and one runaway job can take all memory or PIDs from
# sshd and the network stack. Bounded, an overloaded host degrades (jobs slow down, one job is
# killed) and stays reachable.
#
# One drop-in per named runner unit, 30-heavy-bounds.conf:
#
#   CPUWeight=50     system services (sshd, systemd-networkd, journald) and unbounded runner
#                    units keep the default 100, so under full load they get twice a heavy
#                    unit's CPU share. Idle CPU is not limited: a heavy job alone still gets
#                    every core. CPU_WEIGHT sets another weight for one call: 20 for a long job
#                    that can give up CPU (one that, at equal weight, pushed a timing-sensitive
#                    job on the same host into its timeout while using under half of its own
#                    timeout), 100 or more for the runners of a repository that has priority
#                    over the others on the host (scripts/vps/README.md, "Bounding a runner").
#   MemoryHigh=2560M above it the kernel reclaims the unit's page cache and throttles its
#                    allocations; the job slows down.
#   MemoryMax=3G     the OOM killer acts inside the unit only: the job goes red (a re-runnable
#                    check), the host keeps its memory.
#   TasksMax=4096    a fork loop ends inside the unit, not at the host's PID limit.
#
# Basis for the numbers: one full suite peaked at 2466 MB host-wide, and before the bound every
# bounded unit's `memory.peak` (page cache included) stayed below 2.7 GB and its `pids.peak`
# below 340.
#
# Idempotent: re-running overwrites the same drop-in and reloads systemd. The reload applies the
# cgroup limits to running units; a running job is not restarted. Undo: delete
# 30-heavy-bounds.conf from each unit's .d directory and run `systemctl daemon-reload`.
#
# Usage: run as root over SSH with the bounded runner names of that host as arguments, one call
# per weight:
#
#   ssh -o BatchMode=yes anwisa-vps2 'bash -s -- <runner-a> <runner-b>' \
#     < scripts/vps/install-heavy-runner-bounds.sh
#   ssh -o BatchMode=yes anwisa-vps2 'CPU_WEIGHT=20 bash -s -- <runner-c>' \
#     < scripts/vps/install-heavy-runner-bounds.sh
set -uo pipefail

if [ "$#" -eq 0 ]; then
  echo "FAIL: name the bounded runners of this host as arguments"
  exit 1
fi

weight="${CPU_WEIGHT:-50}"
case "$weight" in ''|*[!0-9]*) echo "FAIL: CPU_WEIGHT must be a number"; exit 1;; esac

fail=0
units=""
for name in "$@"; do
  u="$(systemctl list-unit-files "actions.runner.*.$name.service" --no-legend | awk '{print $1}')"
  if [ -z "$u" ]; then
    echo "FAIL: no actions.runner.*.$name.service unit on this host"; fail=1; continue
  fi
  units="$units $u"
  dir="/etc/systemd/system/$u.d"
  mkdir -p "$dir"
  cat > "$dir/30-heavy-bounds.conf" <<EOF
# Installed by scripts/vps/install-heavy-runner-bounds.sh. See that script's header
# for why; do not hand-edit, re-run the script instead.
[Service]
CPUWeight=$weight
MemoryHigh=2560M
MemoryMax=3G
TasksMax=4096
EOF
  echo "== drop-in: $u =="
done

systemctl daemon-reload || { echo "FAIL: daemon-reload"; fail=1; }

echo "== verify =="
for u in $units; do
  cg="/sys/fs/cgroup/system.slice/$u"
  printf '%s %s' "$u" "$(systemctl show "$u" -p CPUWeight -p MemoryHigh -p MemoryMax -p TasksMax | tr '\n' ' ')"
  if [ -d "$cg" ]; then
    printf 'cgroup cpu.weight=%s memory.high=%s memory.max=%s pids.max=%s' \
      "$(cat "$cg/cpu.weight")" "$(cat "$cg/memory.high")" "$(cat "$cg/memory.max")" "$(cat "$cg/pids.max")"
    [ "$(cat "$cg/memory.max")" = "3221225472" ] || { printf ' FAIL: memory.max not applied'; fail=1; }
  fi
  echo
done

if [ "$fail" -ne 0 ]; then
  echo "== install-heavy-runner-bounds.sh FINISHED WITH FAILURES - see FAIL lines above =="
  exit 1
fi
echo "== install-heavy-runner-bounds.sh done =="
