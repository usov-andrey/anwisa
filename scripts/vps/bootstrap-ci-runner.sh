#!/usr/bin/env bash
# Suite runner setup for a CI host: rokit and the tools it manages, gh, Pester, and one GitHub
# Actions runner with the default labels as a systemd service of the unprivileged `rfg` user.
# Idempotent: safe to re-run (each run with a fresh token re-registers the runner, which is
# harmless - `config.sh --replace` swaps out any prior registration under the same name). Run as
# root over SSH, after scripts/vps/bootstrap-vps.sh has created the `rfg` user:
#
#   gh api -X POST repos/<owner>/<repo>/actions/runners/registration-token --jq .token
#
#   ssh -o BatchMode=yes anwisa-vps1 \
#     'RUNNER_TOKEN=<token> REPO_URL=https://github.com/<owner>/<repo> RUNNER_NAME=<name> RUNNER_DIR_NAME=actions-runner-<x> bash -s' \
#     < scripts/vps/bootstrap-ci-runner.sh
#
# RUNNER_TOKEN is a short-lived registration token, not a PAT - mint it right before running this
# script. REPO_URL names the private repository the runner serves.
#
# Everything below runs as `rfg` except the systemd service install itself (svc.sh install/start
# need root, so they run as root against rfg's runner directory). The runner is not run as root,
# following GitHub's own recommendation.
set -uo pipefail

: "${RUNNER_TOKEN:?RUNNER_TOKEN must be set to a fresh registration token (see header comment)}"
: "${REPO_URL:?REPO_URL must be set to https://github.com/<owner>/<repo> of the repository the runner serves (see header comment)}"
RUNNER_VERSION="${RUNNER_VERSION:-2.336.0}"
RUNNER_NAME="${RUNNER_NAME:-vps-linux-01}"
# RUNNER_DIR_NAME: the runner's local directory under /home/rfg, same purpose as
# bootstrap-gates-runner.sh's parameter of the same name. Every runner on a host needs its own
# directory: a second runner registered with the defaults would collide with the first one's
# install.
RUNNER_DIR_NAME="${RUNNER_DIR_NAME:-actions-runner}"
# RFG_HOME_DIR / INSTALL_BIN_DIR: the two roots the rokit-managed tools step and its
# "== versions ==" probe below write into and read from. Overridable so
# scripts/tests/bootstrap-ci-runner-rokit-shims.tests.ps1 can run that exact block against a
# throwaway fixture directory instead of the real /home/rfg and /usr/local/bin (root-owned, not
# writable by a test, and not something a test should touch even if it could). Every other section
# of this script keeps its literal /home/rfg and /usr/local/bin paths.
RFG_HOME_DIR="${RFG_HOME_DIR:-/home/rfg}"
INSTALL_BIN_DIR="${INSTALL_BIN_DIR:-/usr/local/bin}"

fail=0

echo "== rokit (system-wide, /usr/local/bin) =="
# rokit's own installer defaults to a per-user ~/.rokit; the runner service does not source any
# user's shell profile, so the shims need to live somewhere already on every process's PATH.
# /usr/local/bin is on the runner service's PATH (its journal line shows `.path=`) and is
# root-owned and world-readable, which makes it safe to share between `rfg` (the interactive rokit
# install below) and the runner service.
if ! command -v rokit >/dev/null 2>&1; then
  tmp="$(mktemp -d)"
  arch="$(uname -m)"
  case "$arch" in
    x86_64|aarch64) ;;
    *) echo "FAIL: unsupported arch for rokit: $arch"; fail=1 ;;
  esac
  if [ "$fail" -eq 0 ]; then
    rokit_version="$(curl -fsSL https://api.github.com/repos/rojo-rbx/rokit/releases/latest | grep -m1 '"tag_name"' | sed -E 's/.*"v?([^"]+)".*/\1/')"
    # Asset name as published since rokit 1.x: rokit-<ver>-linux-<arch>.zip. The older
    # "<arch>-unknown-linux-gnu" name returns 404 on current tags; it stays as the fallback for
    # older ones.
    if ! curl -fsSL "https://github.com/rojo-rbx/rokit/releases/download/v${rokit_version}/rokit-${rokit_version}-linux-${arch}.zip" -o "$tmp/rokit.zip"; then
      curl -fsSL "https://github.com/rojo-rbx/rokit/releases/download/v${rokit_version}/rokit-${rokit_version}-${arch}-unknown-linux-gnu.zip" -o "$tmp/rokit.zip" \
        || { echo "FAIL: rokit ${rokit_version} download failed under both asset names"; fail=1; }
    fi
    if [ "$fail" -eq 0 ]; then
      unzip -q -o "$tmp/rokit.zip" -d "$tmp"
      install -m 755 "$tmp/rokit" /usr/local/bin/rokit
    fi
  fi
  rm -rf "$tmp"
fi
command -v rokit >/dev/null 2>&1 || { echo "FAIL: rokit still not on PATH after install"; fail=1; }

echo "== rokit-managed tools (rojo/selene/stylua/luau-lsp/lune) =="
# rokit resolves tool versions from a project's rokit.toml, so this step clones REPO_URL for its
# manifest. The workflow's own `rokit install` step does the same per checkout at job time; this
# step primes the shared cache once, so the FIRST job on a fresh runner does not pay for five tool
# downloads under load.
#
# The files installed at /usr/local/bin/<tool> are wrapper scripts, never copies of rokit's shim.
# All five tools share ONE shim binary, byte-identical to /usr/local/bin/rokit itself. The shim
# resolves a version from a rokit.toml reachable from cwd and then execs the real downloaded
# binary from ~/.rokit/tool-storage by absolute path. With no rokit.toml in reach it falls back to
# a bare PATH search for its OWN name, and sudo resets PATH to secure_path, which puts
# /usr/local/bin first. A shim copy at /usr/local/bin/rojo, invoked as `sudo -u rfg rojo
# --version` from any cwd without a rokit.toml, therefore finds itself and execs itself forever:
# thousands of recursive processes within minutes and a host out of memory.
#
# So no manifest-less cwd ever reaches the shim from this entry point. `rokit install` resolves
# every tool against the cloned repository's rokit.toml; that manifest is copied to a persistent,
# world-readable directory (manifest_dir, below) BEFORE $tmp_repo is removed, and each tool gets a
# small wrapper SCRIPT at /usr/local/bin/<tool>. The wrapper stays in the caller's cwd when a
# rokit.toml is in reach, else cd's into manifest_dir, and then execs the real shim by its absolute
# path (/home/rfg/.rokit/bin/<tool>, never a bare name via PATH). The shim then always finds a
# rokit.toml and always takes the manifest-driven exec path. Each wrapper is a short text script
# naming its own tool, so the five files have five distinct md5sums, none equal to rokit's.
tmp_repo="$(mktemp -d)"
# A unique per-invocation file via `mktemp`, not a fixed shared path such as /tmp/rokit-clone.err:
# on a persistent, reused self-hosted runner a fixed path can already exist, owned by whatever
# user an earlier job left behind. Opening it for writing then fails with "Permission denied"
# before `git clone` even runs, the `if` below counts as failed, and the SKIP branch prints that
# earlier job's stale clone error instead of this run's own.
clone_err="$(mktemp)"
# First line of every wrapper written below. The SKIP branch and the "== versions ==" probe use it
# to tell this script's own wrapper from a stale raw rokit shim copy. Wrappers written by earlier
# versions of this script carry a longer first line that starts with this same text, so a
# fixed-string match still recognises them.
ROKIT_WRAPPER_MARKER="Installed by scripts/vps/bootstrap-ci-runner.sh"
if sudo -u rfg git clone --depth 1 "$REPO_URL" "$tmp_repo" 2>"$clone_err"; then
  ( cd "$tmp_repo" && sudo -u rfg rokit install --no-trust-check )
  manifest_dir="$RFG_HOME_DIR/.rokit-manifest"
  sudo -u rfg mkdir -p "$manifest_dir"
  if [ -f "$tmp_repo/rokit.toml" ]; then
    sudo -u rfg cp "$tmp_repo/rokit.toml" "$manifest_dir/rokit.toml"
  else
    echo "FAIL: $tmp_repo/rokit.toml missing after clone - cannot build a manifest-safe wrapper"; fail=1
  fi
  [ -f "$tmp_repo/rokit.lock" ] && sudo -u rfg cp "$tmp_repo/rokit.lock" "$manifest_dir/rokit.lock"
  for tool in rojo selene stylua luau-lsp lune; do
    src="$RFG_HOME_DIR/.rokit/bin/$tool"
    if [ -f "$src" ]; then
      cat > "$INSTALL_BIN_DIR/$tool" <<WRAPPEREOF
#!/usr/bin/env bash
# $ROKIT_WRAPPER_MARKER - see that script's
# "rokit-managed tools" section for why this is a wrapper, not a copy of the rokit shim. Do
# not hand-edit; re-run bootstrap-ci-runner.sh instead.
#
# Bounded walk up from the CALLER's own cwd looking for a reachable rokit.toml (same shape and
# cap as rokit's own manifest discovery) BEFORE falling back to the shared manifest dir below.
# A caller already inside a real project checkout keeps its cwd, so the real tool's cwd-relative
# behavior (sourcemap and require paths, scripts that assume the project root as cwd) is
# unchanged. Only when nothing is found within depth 10 does it cd to the manifest dir, so the
# real tool never runs with no rokit.toml in reach and the shim never falls back to its PATH
# self-lookup.
__rokit_wrapper_dir="\$PWD"
__rokit_wrapper_depth=0
__rokit_wrapper_found=""
while [ "\$__rokit_wrapper_depth" -le 10 ]; do
    if [ -f "\$__rokit_wrapper_dir/rokit.toml" ]; then
        __rokit_wrapper_found="\$__rokit_wrapper_dir"
        break
    fi
    __rokit_wrapper_parent=\$(dirname "\$__rokit_wrapper_dir")
    if [ "\$__rokit_wrapper_parent" = "\$__rokit_wrapper_dir" ]; then
        break
    fi
    __rokit_wrapper_dir="\$__rokit_wrapper_parent"
    __rokit_wrapper_depth=\$((__rokit_wrapper_depth + 1))
done
if [ -z "\$__rokit_wrapper_found" ]; then
    cd "$manifest_dir" || exit 1
fi
exec "$src" "\$@"
WRAPPEREOF
      chmod 755 "$INSTALL_BIN_DIR/$tool"
    else
      echo "FAIL: $tool shim missing after rokit install"; fail=1
    fi
  done
else
  echo "SKIP: could not clone $REPO_URL as rfg (private repo, no local git credentials on this box - expected outside CI) - rokit-managed tools will be primed by the workflow's own 'rokit install' step on first job instead"; cat "$clone_err"
  # A host bootstrapped before the wrappers existed can still carry raw rokit shim copies at
  # $INSTALL_BIN_DIR/<tool>. The SKIP path never rewrites them, so the recursion described above
  # would stay armed and the "== versions ==" probe below would set it off (host out of
  # processes, "cannot spawn async-io thread"). Anything there that is not this script's own
  # wrapper is moved aside (reversible: rename it back), never run.
  for tool in rojo selene stylua luau-lsp lune; do
    if [ -e "$INSTALL_BIN_DIR/$tool" ] && ! grep -qF "$ROKIT_WRAPPER_MARKER" "$INSTALL_BIN_DIR/$tool" 2>/dev/null; then
      mv -f "$INSTALL_BIN_DIR/$tool" "$INSTALL_BIN_DIR/$tool.stale-shim"
      echo "NOTE: moved stale non-wrapper $INSTALL_BIN_DIR/$tool to $tool.stale-shim (a raw rokit shim copy execs itself without a rokit.toml in reach)"
    fi
  done
fi
rm -f "$clone_err"
rm -rf "$tmp_repo"

echo "== gh CLI (needed by scripts/tests) =="
if ! command -v gh >/dev/null 2>&1; then
  mkdir -p -m 755 /etc/apt/keyrings
  curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg -o /etc/apt/keyrings/githubcli-archive-keyring.gpg
  chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" > /etc/apt/sources.list.d/github-cli.list
  apt-get update -y
  apt-get install -y gh
fi
command -v gh >/dev/null 2>&1 || { echo "FAIL: gh still not on PATH after install"; fail=1; }

echo "== Pester >=5.0.0 (needed by scripts/tests) =="
if ! pwsh -NoProfile -Command 'exit [int](-not (Get-Module -ListAvailable Pester | Where-Object Version -ge "5.0.0"))'; then
  pwsh -NoProfile -Command 'Install-Module -Name Pester -MinimumVersion 5.0.0 -Force -SkipPublisherCheck -Scope AllUsers'
fi
pwsh -NoProfile -Command 'exit [int](-not (Get-Module -ListAvailable Pester | Where-Object Version -ge "5.0.0"))' \
  || { echo "FAIL: Pester >=5.0.0 still not available after install"; fail=1; }

echo "== GitHub Actions runner (systemd service, user rfg) =="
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

# --replace makes GitHub-side re-registration idempotent under a re-run with a fresh token: it
# swaps out any prior registration under the same RUNNER_NAME on GitHub's side instead of failing
# "already configured" THERE. It does NOT help with the separate, purely LOCAL refusal handled in
# configure_runner below. --unattended: no interactive prompts over a non-interactive SSH pipe. No
# --disableupdate: runner autoupdate stays on.
#
# `--labels self-hosted,linux` here MUST stay disjoint from the lane labels of
# scripts/vps/bootstrap-gates-runner.sh (`gates` and the like, registered with
# `--no-default-labels`) - never add a lane label to this runner. That script's header ("Disjoint
# labels") carries the reasoning: a shared label lets GitHub schedule either workflow onto either
# runner, and the short lane jobs then queue behind the long suite jobs.
#
# configure_runner checks config.sh's exit code, so a failed registration stops the script before
# svc.sh install/start instead of ending in "bootstrap-ci-runner.sh done" with no FAIL line. Such
# failures include a stale local .runner/.credentials file from an earlier registration in the same
# directory ("Cannot configure the runner because it is already configured..."), an expired or
# invalid RUNNER_TOKEN, no network, and revoked repository access. `--replace` only prevents a
# GitHub-side name conflict; config.sh applies the local refusal whenever a `.runner` file already
# exists in $runner_dir. The "already configured" refusal is not a failure: the directory already
# holds a working registration under this RUNNER_NAME, so it is logged and the script continues.
# Any OTHER config.sh failure sets fail=1 and stops here, before svc.sh install/start runs. It is a
# function, not inlined at the call site, so scripts/tests/bootstrap-ci-runner-configure.tests.ps1
# can extract and run this exact logic against a fake config.sh without root, network or a real
# registration. It stays inside this single self-contained file because the script runs piped over
# SSH (`bash -s < bootstrap-ci-runner.sh`), with no local checkout to source a sibling file from.
configure_runner() {
  local dir="$1"
  local output status
  output="$(cd "$dir" && sudo -u rfg ./config.sh \
      --url "$REPO_URL" \
      --token "$RUNNER_TOKEN" \
      --name "$RUNNER_NAME" \
      --labels self-hosted,linux \
      --work _work \
      --unattended \
      --replace 2>&1)"
  status=$?
  echo "$output"
  if [ "$status" -eq 0 ]; then
    return 0
  fi
  if echo "$output" | grep -qi "already configured"; then
    echo "NOTE: config.sh reports $dir is already configured (local .runner/.credentials already present) - reusing the existing registration under RUNNER_NAME=$RUNNER_NAME, continuing consciously."
    return 0
  fi
  echo "FAIL: config.sh exited $status - see its output above"
  return 1
}

if ! configure_runner "$runner_dir"; then
  echo "== bootstrap-ci-runner.sh FINISHED WITH FAILURES - see FAIL lines above =="
  exit 1
fi

# Uninstall any existing service registration first - svc.sh install refuses to run twice, and a
# re-run of this script (e.g. after a runner version bump) needs to be able to replace it cleanly.
if [ -f "$runner_dir/svc.sh" ] && "$runner_dir/svc.sh" status 2>/dev/null | grep -q "Active:"; then
  ( cd "$runner_dir" && ./svc.sh stop; ./svc.sh uninstall )
fi
( cd "$runner_dir" && ./svc.sh install rfg )

echo "== boot-time-sync + self-restart hardening =="
# Applied before the first start, not after: a fresh runner never sees a single boot without it.
# Inlined rather than sourced from install-runner-resilience.sh: this script runs piped over SSH
# as `bash -s < bootstrap-ci-runner.sh`, so there is no local file for a sibling script to resolve
# against - the same self-contained shape as the other scripts/vps/*.sh scripts.
# install-runner-resilience.sh stays the standalone entry point for a runner this script did not
# install, such as the lane runners of bootstrap-gates-runner.sh; its header carries the
# rationale. Keep the two drop-in texts in sync by hand if they ever change.
if ! systemctl enable systemd-time-wait-sync.service; then
  echo "FAIL: could not enable systemd-time-wait-sync.service"; fail=1
fi
runner_unit="$(systemctl list-unit-files 'actions.runner.*.service' --no-legend | awk -v n="$RUNNER_NAME" '$1 ~ n"\\.service$" {print $1}')"
if [ -z "$runner_unit" ]; then
  echo "FAIL: could not find the actions.runner.*.service unit svc.sh install just created for RUNNER_NAME=$RUNNER_NAME"
  fail=1
else
  dropin_dir="/etc/systemd/system/$runner_unit.d"
  mkdir -p "$dropin_dir"
  cat > "$dropin_dir/10-boot-time-sync-and-restart.conf" <<'EOF'
# Installed by bootstrap-ci-runner.sh / install-runner-resilience.sh.
# See install-runner-resilience.sh's header for the reasons behind these two
# settings - do not hand-edit, re-run the script instead.
[Unit]
After=network-online.target time-sync.target
Wants=network-online.target time-sync.target

[Service]
Restart=always
RestartSec=10
EOF
  cat > "$dropin_dir/20-start-limit.conf" <<'EOF'
# Installed by bootstrap-ci-runner.sh / install-runner-resilience.sh.
# Bounds Restart=always above: 5 restarts per 5-minute window, then the unit
# goes to `failed` instead of hammering GitHub's API forever.
[Unit]
StartLimitIntervalSec=300
StartLimitBurst=5
EOF
  systemctl daemon-reload || { echo "FAIL: daemon-reload"; fail=1; }
fi

( cd "$runner_dir" && ./svc.sh start )

sleep 3
( cd "$runner_dir" && ./svc.sh status ) | grep -q "Active: active (running)" \
  || { echo "FAIL: runner service not active after install/start"; fail=1; }
systemctl is-enabled --quiet "actions.runner.$(basename "$REPO_URL" | tr '[:upper:]' '[:lower:]')*" 2>/dev/null \
  || echo "NOTE: is-enabled check is best-effort (unit name is generated by svc.sh) - service status above is the authoritative check"

echo "== versions =="
rokit --version
gh --version
pwsh -NoProfile -Command '(Get-Module -ListAvailable Pester | Sort-Object Version -Descending | Select-Object -First 1).Version'
# The /usr/local/bin/<tool> files installed above are wrapper scripts that always reach a
# rokit.toml before invoking the real rokit shim by absolute path, so a plain
# `sudo -u rfg <tool> --version` is safe here regardless of the caller's cwd: the shim never falls
# back to the PATH self-lookup that recurses (a load average in the hundreds on a 4-core host
# within minutes, and the script never returns). `timeout` stays as defense in depth, not as the
# primary guard. If a runaway tree ever has to be killed, use `pkill -x <tool>` - `pkill -f` also
# matches the ssh session carrying this script and kills it.
for tool in rojo selene stylua luau-lsp lune; do
  # Only this script's own wrapper is ever probed: a stale raw shim copy is the recursion itself,
  # and `timeout 20` cannot stop a recursion that forks faster than it kills.
  if [ -x "$INSTALL_BIN_DIR/$tool" ] && grep -qF "$ROKIT_WRAPPER_MARKER" "$INSTALL_BIN_DIR/$tool" 2>/dev/null; then
    timeout 20 sudo -u rfg -H "$tool" --version \
      || echo "NOTE: $tool --version did not answer within 20 s (see FAIL lines above if the rokit-managed tools step failed)"
  else
    echo "NOTE: $INSTALL_BIN_DIR/$tool not installed - the rokit-managed tools step above was skipped or failed; the workflow's own rokit install step will do it on the first job instead"
  fi
done

if [ "$fail" -ne 0 ]; then
  echo "== bootstrap-ci-runner.sh FINISHED WITH FAILURES - see FAIL lines above =="
  exit 1
fi
echo "== bootstrap-ci-runner.sh done =="
