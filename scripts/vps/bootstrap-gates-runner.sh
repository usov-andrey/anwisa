#!/usr/bin/env bash
# Registers a lane runner on a CI host: a runner whose only label is one lane label (`gates` by
# default, RUNNER_LABELS), so only the workflows that ask for that label reach it - for example a
# lane of short gate jobs that must never queue behind a 20-30 minute suite.
#
# Sibling to bootstrap-ci-runner.sh, not a variant of it: it does NOT install rokit, the tools it
# manages (rojo/selene/stylua/luau-lsp/lune) or Pester. A gate job runs one `scripts/*-check.ps1`
# script that shells out to `gh`, with no game toolchain and no test framework; that stack would
# be dead weight on every short job and would blur why two kinds of runner exist.
#
# Preconditions (installed by bootstrap-vps.sh and bootstrap-ci-runner.sh, which run first on a
# fresh host - this script only checks them):
#   - `pwsh` (every gate script's interpreter)
#   - `gh` (every gate script's client)
#   - `git`, and the unprivileged `rfg` user bootstrap-vps.sh creates
#
# Run as root over SSH, with a fresh registration token of the target repository:
#
#   gh api -X POST repos/<owner>/<repo>/actions/runners/registration-token --jq .token
#
#   ssh -o BatchMode=yes anwisa-vps1 \
#     'RUNNER_TOKEN=<token> REPO_URL=https://github.com/<owner>/<repo> RUNNER_NAME=<name> RUNNER_DIR_NAME=actions-runner-<x> bash -s' \
#     < scripts/vps/bootstrap-gates-runner.sh
#
# Then, right after (the resilience drop-ins do not apply themselves - see the NOTE at the end):
#
#   ssh -o BatchMode=yes anwisa-vps1 'bash -s' < scripts/vps/install-runner-resilience.sh
#
# == Disjoint labels ==
#
#   suite runner (bootstrap-ci-runner.sh)   labels: self-hosted, Linux, X64 -> runs-on: [self-hosted, linux]
#   lane runner (this script)               labels: <lane> ONLY             -> runs-on: [<lane>]
#
# `--no-default-labels --labels "$RUNNER_LABELS"` below is the entire mechanism. Drop
# `--no-default-labels` or add `self-hosted`/`Linux`/`X64` by hand, and this runner also answers
# `runs-on: [self-hosted, linux]`: a long suite job can then land on the lane and the short lane
# jobs queue behind it. The reverse matters as much: every job of a lane workflow asks for the
# lane label alone, never `[self-hosted, linux]`.
#
# == If this runner goes down ==
#
# Rejected: giving a suite runner the lane label as a fallback. GitHub schedules a job onto ANY
# idle runner whose labels match, not onto a designated primary with a fallback, so a shared lane
# label would let lane jobs land on the suite runner routinely, not only during an outage - a
# permanent queue risk traded for a rare single-point-of-failure risk.
#
# Instead the lane runner relies on install-runner-resilience.sh, applied to every
# `actions.runner.*.service` unit on the host: boot-time-sync ordering plus
# `Restart=always`/`RestartSec=10`/`StartLimitBurst=5`, so a crash or a cold-boot clock race heals
# itself within seconds, and a runner whose restarts are exhausted shows as `failed` in
# `systemctl is-failed`. Changing this trade is an explicit decision that cites this comment, not
# a label added under outage pressure.
#
# == Idempotent, with one caveat ==
#
# Re-running with a fresh token is safe when this script (same RUNNER_DIR_NAME) already owns the
# local install: `config.sh --replace` swaps the registration under the same RUNNER_NAME. It is
# NOT safe against a host where a runner of that name was registered by hand from a DIFFERENT
# local directory: `--replace` invalidates that registration on GitHub's side, but the old
# directory's systemd service is not this script's to find or remove and stays behind pointing at
# a dead registration. Before running it on such a host, run `ls -la /home/rfg/ | grep -i actions`
# and either point RUNNER_DIR_NAME at the directory found, or remove the old runner first with
# remove-runner.sh as a separate, deliberate step.
set -uo pipefail

: "${RUNNER_TOKEN:?RUNNER_TOKEN must be set to a fresh registration token (see header comment)}"
: "${REPO_URL:?REPO_URL must be set to https://github.com/<owner>/<repo> of the repository the runner serves (see header comment)}"
RUNNER_VERSION="${RUNNER_VERSION:-2.336.0}"
RUNNER_NAME="${RUNNER_NAME:-vps-linux-02-gates}"
RUNNER_DIR_NAME="${RUNNER_DIR_NAME:-actions-runner-gates}"
# RUNNER_LABELS: the single lane label this runner answers to, `gates` by default. Still
# --no-default-labels: the lane label is the runner's ONLY label, so no other workflow's `runs-on`
# can match it by accident.
RUNNER_LABELS="${RUNNER_LABELS:-gates}"

fail=0

echo "== preconditions (pwsh/gh/git - installed by bootstrap-ci-runner.sh, not here) =="
command -v pwsh >/dev/null 2>&1 || { echo "FAIL: pwsh not found - run bootstrap-ci-runner.sh on this box first"; fail=1; }
command -v gh >/dev/null 2>&1 || { echo "FAIL: gh not found - run bootstrap-ci-runner.sh on this box first"; fail=1; }
command -v git >/dev/null 2>&1 || { echo "FAIL: git not found - run bootstrap-vps.sh on this box first"; fail=1; }
id rfg >/dev/null 2>&1 || { echo "FAIL: user 'rfg' not found - run bootstrap-vps.sh on this box first"; fail=1; }
if [ "$fail" -ne 0 ]; then
  echo "== bootstrap-gates-runner.sh FINISHED WITH FAILURES - see FAIL lines above =="
  exit 1
fi

echo "== GitHub Actions runner (systemd service, user rfg, gates lane only) =="
runner_dir="/home/rfg/$RUNNER_DIR_NAME"
sudo -u rfg mkdir -p "$runner_dir"
if [ ! -f "$runner_dir/config.sh" ]; then
  tmp_tgz="$(mktemp --suffix=.tar.gz)"
  curl -fsSL -o "$tmp_tgz" \
    "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz"
  # mktemp creates the file with mode 0600, owned by root, which `sudo -u rfg tar` cannot read
  # (`tar (child): Permission denied`). World-readable is fine here: it is a public GitHub release
  # tarball, deleted right below.
  chmod 644 "$tmp_tgz"
  sudo -u rfg tar xzf "$tmp_tgz" -C "$runner_dir"
  rm -f "$tmp_tgz"
fi

# --no-default-labels --labels: see "Disjoint labels" above - this is the whole mechanism, do not
# change it in isolation. --replace makes re-registration idempotent under the caveat documented
# above. --unattended: no interactive prompts over a non-interactive SSH pipe. No
# --disableupdate, same as bootstrap-ci-runner.sh: autoupdate stays on.
( cd "$runner_dir" && sudo -u rfg ./config.sh \
    --url "$REPO_URL" \
    --token "$RUNNER_TOKEN" \
    --name "$RUNNER_NAME" \
    --no-default-labels \
    --labels "$RUNNER_LABELS" \
    --work _work \
    --unattended \
    --replace )

# Uninstall any existing service registration first - svc.sh install refuses to run twice, same
# reasoning as bootstrap-ci-runner.sh's comment on this step.
if [ -f "$runner_dir/svc.sh" ] && "$runner_dir/svc.sh" status 2>/dev/null | grep -q "Active:"; then
  ( cd "$runner_dir" && ./svc.sh stop; ./svc.sh uninstall )
fi
( cd "$runner_dir" && ./svc.sh install rfg )
( cd "$runner_dir" && ./svc.sh start )

sleep 3
( cd "$runner_dir" && ./svc.sh status ) | grep -q "Active: active (running)" \
  || { echo "FAIL: gates runner service not active after install/start"; fail=1; }

echo "== NOTE: resilience hardening is a separate, required follow-up step =="
echo "Run scripts/vps/install-runner-resilience.sh next (see this script's header) - it is"
echo "not inlined here so the drop-in content has exactly one other place it can drift from"
echo "(bootstrap-ci-runner.sh already inlines it for the runner it installs)."

echo "== versions =="
gh --version
pwsh -NoProfile -Command '$PSVersionTable.PSVersion.ToString()'

if [ "$fail" -ne 0 ]; then
  echo "== bootstrap-gates-runner.sh FINISHED WITH FAILURES - see FAIL lines above =="
  exit 1
fi
echo "== bootstrap-gates-runner.sh done =="
