# CI host SSH access

Not required reading. Read it when a task needs the CI hosts, or when deciding whether a remote
command is in scope. Procedures are in the runbook,
[scripts/vps/README.md](../../scripts/vps/README.md).

## Rules

- **Agents operate the CI hosts.** The hosts and their runners are run by agents; the owner is
  never asked about them, never logs in and never runs a command there. "The owner does it on
  the host" is not an outcome a task may have: a finding that needs a host change becomes an
  agent task.
- **Task ownership is the grant.** An agent working a task that needs a host change makes it, with
  no separate approval per action. Reviewers stay read-only.
- **Every device can operate the hosts.** Each device (a Mac, a Windows PC) has its own key and its
  own `~/.ssh/config` entries for the aliases `anwisa-vps1` and `anwisa-vps2`; every command
  addresses a host by its alias. Setting up a new device: runbook, "Access from every device".
- **Host details stay private.** Host addresses, SSH users and ports live only in each device's
  SSH configuration. They never appear in this repository, an issue, a PR, a commit message or a
  log. The diagnostics tool masks them in its output for the same reason: IPv4 addresses, the user
  in ssh's `<user>@<host>` messages and the port in `port <n>` and `[<host>]:<n>`. Before a DNS
  name the user is masked only in ssh's `: Permission denied` and quoted forms, and host names stay
  as printed, so a `HostName` set to a DNS name shows in ssh's error lines: read the output before
  pasting it anywhere and replace such a name.
- **Keys never travel.** A private key is never printed, committed, or copied into git, an issue,
  a PR or a chat, and never moves to another device. Only public keys are exchanged.
- **Non-interactive only.** Commands run with `ssh -o BatchMode=yes`; no step waits for a password
  or a prompt.
- **No self-hosted runner for this repository.** The hosts carry the runners of private consuming
  repositories. This public repository runs on GitHub-hosted runners only
  ([ADR-014](../decisions/ADR-014-how-anwisa-opens.md)).

## Read-only diagnostics

Read-only work needs no task of its own. `scripts/ci-host-diagnose.ps1` runs one fixed remote
command per category (`-Section runners|load|processes|work-size|logs`, or `all`), on both hosts
by default or on the hosts named with `-HostAlias`:

- **runners** - `systemctl list-units` and `status` for every `actions.runner.*` unit: which runners
  exist on the host and whether they are active.
- **load** - `uptime`, `/proc/loadavg`, `free -h`.
- **processes** - `ps aux` filtered to `Runner.Listener` and `Runner.Worker`.
- **work-size** - `du -sh` of each runner's `_work` directory and of the runner directory itself.
- **logs** - the last 50 `journalctl` lines of each `actions.runner.*` unit.

Any other read-only lookup (a one-off `df -h`, reading a specific log) is in scope as well. A
lookup needed more than once becomes a new fixed section of the script, not a free-text command
parameter: a fixed list keeps the tool's output reviewable and keeps it read-only by
construction.

## Mutating work

Bootstrap, registration, relabelling, bounds, restarts, removal and a rebuild from scratch use
the scripts in `scripts/vps/`, run over `ssh -o BatchMode=yes <alias>`. Care, not permission,
governs this work:

- **Idle runners before restarts.** A runner is restarted, re-registered or removed only while it
  runs no job.
- **Second connection before disabling password auth.** Key login is confirmed from a second,
  separate connection before password authentication is turned off.
- **Record how to undo.** The PR or issue of a change states what changed, on which host, and the
  command that undoes it ([ADR-009](../decisions/ADR-009-reversible-actions-without-owner-approval.md)).
- **State what was widened.** A change that weakens access control (a firewall rule,
  authentication) states what was widened and why.
