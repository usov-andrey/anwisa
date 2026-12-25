#!/usr/bin/env bash
# Registers a GitHub Actions runner for another pipeline repository of the same owner on the CI
# host the calling job runs on. It runs inside a workflow job of a private repository whose job
# already runs on a self-hosted runner of that host - never from this public repository, which has
# no self-hosted runner.
#
# It needs no SSH access to the host: the job's own runner already runs there as the unprivileged
# user `rfg`, and the same user registers the new runner next to it, in the layout of
# bootstrap-gates-runner.sh (/home/rfg/<dir>, config.sh --replace --unattended). Unlike
# bootstrap-gates-runner.sh (run as root over SSH) it needs no root: it takes the runner version
# from the runner running the job.
#
# Pipeline repositories run on self-hosted runners only, never on GitHub-hosted runners.
#
# Inputs (environment):
#   RUNNER_TOKEN    registration token of TARGET_REPO, from the Actions secret RUNNER_REG_TOKEN
#                   only; never an input, never printed (the runner masks it, this script never
#                   echoes it either).
#   TARGET_REPO     owner/name, already allow-listed by the calling workflow. Its owner must be
#                   the owner of the repository running the job.
#   NEW_NAME        runner name, e.g. vps2-linux-14-example.
#   NEW_LABELS      extra labels, comma separated (default labels self-hosted,Linux,X64 stay, so
#                   `runs-on: [self-hosted, linux]` in the target repo matches).
#   RUNNER_TEMP     set by the runner; locates the CURRENT runner's install to copy its version.
#   GITHUB_REPOSITORY_OWNER
#                   set by the runner; the only owner TARGET_REPO may name.
#
# Supervision of the new runner, in order of preference:
#   1. `sudo -n` works -> systemd unit via svc.sh (user rfg) plus the drop-in of
#      install-runner-resilience.sh (Restart=always, RestartSec=10, StartLimitBurst=5).
#   2. no passwordless sudo -> the rfg user's own crontab: @reboot and every minute a keepalive
#      starts run.sh when this directory's Runner.Listener is not alive. cron starts it outside the
#      job's process tree, so the job-end orphan cleanup does not kill it, and it survives a reboot.
#   3. no cron either -> started once, detached, with a clean environment; reported as NOT
#      reboot-safe so the caller knows to fix supervision.
set -euo pipefail

: "${RUNNER_TOKEN:?RUNNER_TOKEN is empty - set the RUNNER_REG_TOKEN secret right before dispatch}"
: "${TARGET_REPO:?}" "${NEW_NAME:?}" "${RUNNER_TEMP:?}" "${GITHUB_REPOSITORY_OWNER:?}"
NEW_LABELS="${NEW_LABELS:-gates}"

[[ "$GITHUB_REPOSITORY_OWNER" =~ ^[A-Za-z0-9-]{1,39}$ ]] || { echo "FAIL: bad owner '$GITHUB_REPOSITORY_OWNER'"; exit 1; }
[[ "$TARGET_REPO" =~ ^${GITHUB_REPOSITORY_OWNER}/[A-Za-z0-9._-]+$ ]] || { echo "FAIL: bad repo '$TARGET_REPO'"; exit 1; }
[[ "$NEW_NAME" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || { echo "FAIL: bad runner name '$NEW_NAME'"; exit 1; }
[[ "$NEW_LABELS" =~ ^[A-Za-z0-9._,-]{1,128}$ ]] || { echo "FAIL: bad labels '$NEW_LABELS'"; exit 1; }

echo "== host =="
echo "hostname=$(hostname) user=$(id -un) nproc=$(nproc)"
uptime
free -h
echo "runner dirs on this host (user $(id -un)):"
ls -d "$HOME"/actions-runner* 2>/dev/null || true
echo "live Runner.Listener processes: $(pgrep -fc 'bin/Runner.Listener' || true)"
echo "toolchain the target repo's jobs will see (same PATH as this runner):"
for t in pwsh git gh rokit lune python3; do
  printf '  %-8s %s\n' "$t" "$( (command -v "$t" >/dev/null && "$t" --version 2>&1 | head -n 1) || echo MISSING)"
done
printf '  %-8s %s\n' ensurepip "$(python3 -c 'import ensurepip; print("ok")' 2>&1 | tail -n 1)"

current_root="${RUNNER_TEMP%/_work/_temp}"
version="$("$current_root/bin/Runner.Listener" --version 2>/dev/null | tr -d '[:space:]')"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "FAIL: cannot read runner version under $current_root"; exit 1; }
echo "runner version (same as this job's runner): $version"

dir="$HOME/actions-runner-$NEW_NAME"
mkdir -p "$dir"
if [ ! -f "$dir/config.sh" ]; then
  tgz="$(mktemp --suffix=.tar.gz)"
  curl -fsSL -o "$tgz" \
    "https://github.com/actions/runner/releases/download/v${version}/actions-runner-linux-x64-${version}.tar.gz"
  tar xzf "$tgz" -C "$dir"
  rm -f "$tgz"
fi

echo "== config.sh (repo $TARGET_REPO, name $NEW_NAME, labels default+$NEW_LABELS) =="
# A clean environment: the new runner must not inherit this job's GITHUB_*/RUNNER_* variables
# (env.sh, run by config.sh, snapshots PATH into .path - the same toolchain PATH this runner has).
( cd "$dir" && env -i HOME="$HOME" PATH="$PATH" LANG="${LANG:-C.UTF-8}" \
    ./config.sh --url "https://github.com/$TARGET_REPO" --token "$RUNNER_TOKEN" \
    --name "$NEW_NAME" --labels "$NEW_LABELS" --work _work --unattended --replace )

listener_alive() { pgrep -f "^$dir/bin/Runner.Listener" >/dev/null 2>&1; }

mode=""
if sudo -n true 2>/dev/null; then
  echo "== supervision: systemd (passwordless sudo present) =="
  ( cd "$dir" && sudo -n ./svc.sh install "$(id -un)" && sudo -n ./svc.sh start )
  unit="$(cat "$dir/.service")"
  sudo -n mkdir -p "/etc/systemd/system/$unit.d"
  printf '%s\n' '[Unit]' 'After=network-online.target time-sync.target' \
    'Wants=network-online.target time-sync.target' 'StartLimitIntervalSec=300' 'StartLimitBurst=5' \
    '[Service]' 'Restart=always' 'RestartSec=10' \
    | sudo -n tee "/etc/systemd/system/$unit.d/10-resilience.conf" >/dev/null
  sudo -n systemctl daemon-reload
  sudo -n systemctl restart "$unit"
  mode="systemd:$unit"
elif command -v crontab >/dev/null 2>&1 && pgrep -x cron >/dev/null 2>&1; then
  echo "== supervision: user crontab (no passwordless sudo) =="
  keep="$dir/keepalive.sh"
  cat > "$keep" <<EOF
#!/bin/sh
# Keepalive for runner $NEW_NAME, started by the runner user's crontab.
# flock: run.sh holds .run.lock for its whole life, so a second copy never starts while the first
# one (or its run-helper restarting the listener after an update) is alive.
pgrep -f "^$dir/bin/Runner.Listener" >/dev/null 2>&1 && exit 0
cd "$dir" || exit 1
setsid nohup flock -n "$dir/.run.lock" ./run.sh >>"$dir/keepalive.log" 2>&1 </dev/null &
EOF
  chmod 755 "$keep"
  # Earlier entries for this runner are found by its keepalive path, which is fixed per runner
  # name, so a re-registration replaces them, whatever tag they carry, instead of adding a pair.
  tag="# anwisa-keepalive:$NEW_NAME"
  { crontab -l 2>/dev/null | grep -vF "$keep " || true
    echo "* * * * * $keep $tag"
    echo "@reboot sleep 30; $keep $tag"
  } | crontab -
  crontab -l | grep -F "$tag"
  mode="cron:$keep"
else
  echo "== supervision: NONE available (no sudo, no cron) - started once, NOT reboot-safe =="
  ( cd "$dir" && env -i HOME="$HOME" PATH="$PATH" LANG="${LANG:-C.UTF-8}" \
      setsid nohup flock -n "$dir/.run.lock" ./run.sh >>"$dir/keepalive.log" 2>&1 </dev/null & )
  mode="detached-once"
fi

echo "== waiting for $dir/bin/Runner.Listener =="
for _ in $(seq 1 30); do
  if listener_alive; then break; fi
  sleep 5
done
if listener_alive; then
  echo "OK: runner $NEW_NAME for $TARGET_REPO is running (supervision $mode)"
else
  echo "FAIL: runner $NEW_NAME did not start within 150 s (supervision $mode)"
  tail -n 40 "$dir/keepalive.log" 2>/dev/null || true
  ls -t "$dir/_diag" 2>/dev/null | head -n 3 || true
  exit 1
fi
