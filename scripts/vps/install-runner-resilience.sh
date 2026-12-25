#!/usr/bin/env bash
# Boot-time clock ordering and self-restart for every runner unit of a CI host.
#
# On a cold boot the host clock can read hours off (a timezone offset applied to a hardware
# clock read) until systemd-timesyncd corrects it. GitHub rejects the runner's session under a
# skewed clock with a misleading error, "The runner registration has been deleted from the
# server, please re-configure", while the registration is intact; the cause is time.
#
# Two settings keep that transient instead of permanent:
#
# 1. The runner starts after the clock is synced. systemd-time-wait-sync.service (ships with
#    systemd) holds time-sync.target until the kernel clock is marked synchronized, but it is
#    not enabled by default. Without it time-sync.target is reached at once, so
#    `After=time-sync.target` alone has no effect.
#
# 2. Restart=always, not Restart=on-failure. The runner's service host (bin/RunnerService.js,
#    which every runner unit execs) handles a listener exit code of 1 by setting
#    `stopping = true` and letting node drain its event loop, so the process exits 0 and the
#    journal shows "Runner listener exited with error code 1" followed by "Deactivated
#    successfully". Restart=on-failure fires only on a non-zero exit or a signal, so it never
#    reacts to this failure. StartLimitIntervalSec/StartLimitBurst bound the restarts: after 5
#    in 5 minutes the unit goes to `failed`, which `systemctl is-failed` and `is-active` both
#    show, instead of retrying GitHub's API forever or sitting enabled but inactive.
#
# Idempotent: re-running overwrites the same two drop-in files with the same content and reloads
# systemd.
#
# Usage: run as root over SSH, any time after a runner service exists. bootstrap-ci-runner.sh
# applies the same drop-ins to the runner it installs; run this script with no arguments to cover
# every `actions.runner.*.service` unit on the host, which is the required follow-up step after
# bootstrap-gates-runner.sh:
#
#   ssh -o BatchMode=yes anwisa-vps1 'bash -s' < scripts/vps/install-runner-resilience.sh
set -uo pipefail

fail=0

echo "== systemd-time-wait-sync.service (blocks time-sync.target until the clock is actually synced) =="
if ! systemctl enable systemd-time-wait-sync.service; then
  echo "FAIL: could not enable systemd-time-wait-sync.service"; fail=1
fi

units="$(systemctl list-unit-files 'actions.runner.*.service' --no-legend | awk '{print $1}')"
if [ -z "$units" ]; then
  echo "FAIL: no actions.runner.*.service units found on this host - nothing to harden"
  exit 1
fi

for u in $units; do
  echo "== drop-in: $u =="
  dir="/etc/systemd/system/$u.d"
  mkdir -p "$dir"

  cat > "$dir/10-boot-time-sync-and-restart.conf" <<'EOF'
# Installed by scripts/vps/install-runner-resilience.sh. See that script's header for the
# reasons behind these two settings - do not hand-edit, re-run the script instead.
[Unit]
After=network-online.target time-sync.target
Wants=network-online.target time-sync.target

[Service]
Restart=always
RestartSec=10
EOF

  cat > "$dir/20-start-limit.conf" <<'EOF'
# Installed by scripts/vps/install-runner-resilience.sh.
# Bounds the Restart=always above: 5 restarts per 5-minute window, then the
# unit goes to `failed` (machine-visible via systemctl is-failed) instead of
# hammering GitHub's registration API forever.
[Unit]
StartLimitIntervalSec=300
StartLimitBurst=5
EOF
done

systemctl daemon-reload || { echo "FAIL: daemon-reload"; fail=1; }

echo "== verify =="
for u in $units; do
  echo "--- $u ---"
  systemctl show "$u" -p After -p Wants -p Restart -p RestartUSec -p StartLimitIntervalUSec -p StartLimitBurst \
    || { echo "FAIL: systemctl show $u"; fail=1; }
done

if [ "$fail" -ne 0 ]; then
  echo "== install-runner-resilience.sh FINISHED WITH FAILURES - see FAIL lines above =="
  exit 1
fi
echo "== install-runner-resilience.sh done =="
