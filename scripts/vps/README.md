# CI hosts: runbook

Scripts in this directory set up and maintain the CI hosts. Policy (who may do what, and what
stays private): [docs/process/ci-host-ssh-access.md](../../docs/process/ci-host-ssh-access.md).

## What the hosts are for

Two Linux hosts, reached only by their SSH aliases `anwisa-vps1` and `anwisa-vps2`, carry the
self-hosted GitHub Actions runners of private consuming repositories.

**This public repository uses GitHub-hosted runners only and must never get a self-hosted runner.**
Workflows of a public repository, pull requests from forks included, would run code on the hosts.
Never mint a registration token for this repository, and never point `REPO_URL` or `TARGET_REPO`
at it.

Every runner runs as the unprivileged user `rfg`, in `/home/rfg/actions-runner-<x>`, as the
systemd unit `actions.runner.<owner>-<repo>.<name>.service` that its `svc.sh` installs. Which
runners exist, where, and with which labels is recorded in the consuming repository's own private
manifest (`ciHosts` of its `.anwisa/factory.json`), never in this tree.

## Who operates them

Agents operate the hosts and the runners; the owner is never asked about them and runs nothing
there. A task that needs a host change is an agent task.

- **Read-only diagnostics** need no task of their own: `scripts/ci-host-diagnose.ps1`
  ([Diagnostics](#diagnostics)), or any other read-only command.
- **Mutating work** (bootstrap, registration, labels, bounds, restarts, removal, a rebuild from
  scratch) follows three care rules:
  1. **Idle runners before restarts.** Restart, re-register or remove a runner only while it runs
     no job: `gh api repos/<owner>/<repo>/actions/runners --jq '.runners[] | [.id, .name, .status, .busy] | @tsv'`
     shows `false` in the `busy` column.
  2. **Second connection before disabling password auth.** Confirm key login from a second,
     separate SSH connection before `disable-password-auth.sh`.
  3. **Record how to undo.** The PR or issue of a change states what changed on which host and the
     command that undoes it.

A change that weakens access control also states what was widened and why. A host broken beyond
repair is wiped and rebuilt from these scripts.

## Access from every device

Every device that operates the hosts (a Mac, a Windows PC) has its own key and its own
`~/.ssh/config` block. The repository holds neither.

1. **One key per device.** Create it on the device; a private key is never copied to another
   device, into git, an issue, a PR or a chat:

   ```
   ssh-keygen -t ed25519 -N "" -f "$HOME/.ssh/anwisa_ci" -C "<device-name>"
   ```

2. **Authorize it.** A public key is not secret. Move `~/.ssh/anwisa_ci.pub` to a device that
   already has access, which appends it to both hosts:

   ```
   ssh -o BatchMode=yes anwisa-vps1 'cat >> ~/.ssh/authorized_keys' < anwisa_ci.pub
   ssh -o BatchMode=yes anwisa-vps2 'cat >> ~/.ssh/authorized_keys' < anwisa_ci.pub
   ```

3. **Add the config block** to `~/.ssh/config` (on Windows `%USERPROFILE%\.ssh\config`):

   ```
   Host anwisa-vps1
       HostName <vps1-address>
       Port <vps1-ssh-port>
       User <ssh-user>
       IdentityFile ~/.ssh/anwisa_ci
       IdentitiesOnly yes

   Host anwisa-vps2
       HostName <vps2-address>
       Port <vps2-ssh-port>
       User <ssh-user>
       IdentityFile ~/.ssh/anwisa_ci
       IdentitiesOnly yes
   ```

   The private values come from a device that already has access: copy its two blocks, and the
   hosts' lines of its `~/.ssh/known_hosts`, over a private channel between the two devices.
   `ssh-keygen -F <address>` prints a host's lines when it listens on port 22, and
   `ssh-keygen -F '[<address>]:<port>'` on any other port. They never go into this repository, an issue, a PR,
   a commit message or a log.
4. **Verify** from the new device:

   ```
   ssh -o BatchMode=yes anwisa-vps1 true && ssh -o BatchMode=yes anwisa-vps2 true
   pwsh -NoProfile -File scripts/ci-host-diagnose.ps1 -Section load
   ```

A device that already has a key under another file name keeps it: only its `IdentityFile` line
names the file.

Revoke a device by deleting its line (named by its `-C` comment) from both hosts' `authorized_keys`.

**On Windows**, run the commands that feed a script with `< file` from Git Bash (part of Git for
Windows; it reads the same `~/.ssh/config` and key), since PowerShell has no `<` redirection. The
rest, `scripts/ci-host-diagnose.ps1` included, run from PowerShell 7 too: they write the key path as
`$HOME/...`, which both shells expand. `.gitattributes` keeps
the scripts LF on every device.

## Bootstrapping a host

On a fresh or rebuilt host, in this order:

```
ssh -o BatchMode=yes anwisa-vps1 'bash -s' < scripts/vps/bootstrap-vps.sh
# confirm key login from a second, separate connection, then:
ssh -o BatchMode=yes anwisa-vps1 'bash -s' < scripts/vps/disable-password-auth.sh
```

`bootstrap-vps.sh` upgrades packages, enables unattended upgrades, installs git, curl and
PowerShell 7, adds missing SSH host keys and creates the `rfg` user. `disable-password-auth.sh`
writes its override to `/etc/ssh/sshd_config.d/10-disable-password-auth.conf` and checks the
effective configuration with `sshd -T`. If key login ever breaks, the way back in is the provider
panel's VNC console. Then register the runners (next section); the first runner of a host is a
suite runner, because `bootstrap-ci-runner.sh` installs the tools the lane runners need.

## Registering a runner

Mint a single-use, short-lived token right before each registration (admin access to the target
repository): `gh api -X POST repos/<owner>/<repo>/actions/runners/registration-token --jq .token`.

Each runner on a host needs its own `RUNNER_NAME` and `RUNNER_DIR_NAME`: the defaults are taken by
the first runner, and a second one with the same directory would collide with its install.

- **Suite runner** (default labels `self-hosted`, `Linux`, `X64`; installs rokit and its tools, gh
  and Pester):

  ```
  ssh -o BatchMode=yes anwisa-vps1 \
    'RUNNER_TOKEN=<token> REPO_URL=https://github.com/<owner>/<repo> RUNNER_NAME=<name> RUNNER_DIR_NAME=actions-runner-<x> bash -s' \
    < scripts/vps/bootstrap-ci-runner.sh
  ```

- **Lane runner** (one label only, `RUNNER_LABELS=<lane>`, default `gates`), then the resilience
  drop-ins, which this script does not apply itself:

  ```
  ssh -o BatchMode=yes anwisa-vps1 \
    'RUNNER_TOKEN=<token> REPO_URL=https://github.com/<owner>/<repo> RUNNER_NAME=<name> RUNNER_DIR_NAME=actions-runner-<x> RUNNER_LABELS=<lane> bash -s' \
    < scripts/vps/bootstrap-gates-runner.sh
  ssh -o BatchMode=yes anwisa-vps1 'bash -s' < scripts/vps/install-runner-resilience.sh
  ```

- **From a job** of a private repository that already runs on the host:
  `register-pipeline-runner.sh` registers a runner for another repository of the same owner as
  the same `rfg` user, with no SSH access (inputs in its header).

Keep the labels of suite runners and lane runners disjoint: GitHub sends a job to any idle runner
whose labels match, so a shared label puts long suite jobs in front of short lane jobs
(`bootstrap-gates-runner.sh`, "Disjoint labels"). Record the runner in the consuming repository's
manifest. Undo: [Removing a runner](#removing-a-runner).

## Relabelling a runner

Labels change through the API, with nothing to do on the host; the next job sees them:

```
gh api repos/<owner>/<repo>/actions/runners --jq '.runners[] | [.id, .name, ([.labels[].name] | join(","))] | @tsv'
gh api -X POST repos/<owner>/<repo>/actions/runners/<id>/labels -f 'labels[]=<label>'   # add
gh api -X DELETE repos/<owner>/<repo>/actions/runners/<id>/labels/<label>              # remove
```

`PUT` on the same `labels` route replaces every custom label at once. Undo is the opposite call.
Update the manifest's `ciHosts.runners[].labels` in the same change: the consuming repository's
config check compares its workflows against them.

## Bounding a runner

`install-heavy-runner-bounds.sh` gives the named runner units of a host a CPU weight and memory and
task limits (`MemoryHigh=2560M`, `MemoryMax=3G`, `TasksMax=4096`), so an overloaded host slows
down and stays reachable instead of losing sshd to a runaway job. One call per weight:

```
ssh -o BatchMode=yes anwisa-vps2 'bash -s -- <runner-a> <runner-b>' < scripts/vps/install-heavy-runner-bounds.sh
ssh -o BatchMode=yes anwisa-vps2 'CPU_WEIGHT=20 bash -s -- <runner-c>' < scripts/vps/install-heavy-runner-bounds.sh
```

CPU weights act only under contention; a job alone on the host still gets every core.

| Weight | Runner units |
|---|---|
| 100 (systemd default, no bound) | system services; short lane runners |
| 50 (`CPU_WEIGHT` default) | heavy suite runners |
| 20 | long jobs that can give up CPU, and the runners of a repository that can wait |
| 100 or more | the runners of a repository that has priority on the host |

The reload applies the limits without restarting a job; the script reads `memory.max` back from
each unit's cgroup. Current weight: `systemctl show -p CPUWeight <unit>`. Undo, per unit:

```
ssh -o BatchMode=yes anwisa-vps2 'rm -f /etc/systemd/system/<unit>.d/30-heavy-bounds.conf && systemctl daemon-reload'
```

## Removing a runner

1. Wait until the runner is idle (`busy` is `false`).
2. Remove it from the host: `remove-runner.sh` stops and disables the unit, removes its unit file
   and drop-ins, refuses while another unit or a live process still uses the directory, and deletes
   the directory.

   ```
   ssh -o BatchMode=yes anwisa-vps1 \
     'RUNNER_UNIT=actions.runner.<owner>-<repo>.<name>.service RUNNER_DIR=/home/rfg/actions-runner-<x> bash -s' \
     < scripts/vps/remove-runner.sh
   ```

3. Deregister it, after the unit is stopped (a listener without a registration loops on restart):
   `gh api -X DELETE repos/<owner>/<repo>/actions/runners/<id>`. A runner removed from the host but
   not deregistered stays `offline` in the API, and a later registration under the same name
   collides with it.
4. Remove it from the consuming repository's manifest.

Undo: register it again ([Registering a runner](#registering-a-runner)).

## Resilience

Every runner unit carries two drop-ins: `10-boot-time-sync-and-restart.conf` (start after
`time-sync.target`, with `systemd-time-wait-sync.service` enabled, and `Restart=always`,
`RestartSec=10`) and `20-start-limit.conf` (at most 5 restarts in 5 minutes). On a cold boot the
host clock can be hours off until it syncs, and GitHub then rejects the runner with "The runner
registration has been deleted from the server" while the registration is intact; the listener
exits 0 on that error, so only `Restart=always` brings it back (header of
`install-runner-resilience.sh`).

`bootstrap-ci-runner.sh` applies the drop-ins to its runner; after any other registration run
`install-runner-resilience.sh`, which covers every runner unit on the host. A runner whose restarts
are exhausted is `failed`:

```
ssh -o BatchMode=yes anwisa-vps1 'systemctl list-units --failed "actions.runner.*"'
ssh -o BatchMode=yes anwisa-vps1 'systemctl reset-failed <unit> && systemctl start <unit>'
```

Start it again only after fixing the cause; a deleted registration needs a new one.

## Diagnostics

`scripts/ci-host-diagnose.ps1` runs fixed read-only commands over `ssh -o BatchMode=yes <alias>`
and masks IPv4 addresses in its output. Unit names in the `runners` and `logs` sections name the
consuming repositories, so share that output only where those repositories are visible. It is advisory: an unreachable host is reported, and the
exit code stays 0.

```
pwsh -NoProfile -File scripts/ci-host-diagnose.ps1                                   # both hosts, every section
pwsh -NoProfile -File scripts/ci-host-diagnose.ps1 -HostAlias anwisa-vps2 -Section logs
```

Sections: `runners` (unit list and status), `load` (uptime, load average, memory), `processes`
(runner listener and worker processes), `work-size` (`_work` and directory sizes), `logs` (last
50 journal lines per runner unit). Anything else is a plain read-only command, for example
`ssh -o BatchMode=yes anwisa-vps1 'df -h /'`; a lookup needed again becomes a new section.
