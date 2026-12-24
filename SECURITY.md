# Security policy

Only the current main branch is maintained. There is no supported security backport
series or guaranteed response time.

Report vulnerabilities through GitHub's private vulnerability reporting on the public
repository: [Security → Report a vulnerability](https://github.com/usov-andrey/anwisa/security/advisories/new).
Describe the affected commit, reproduction, impact and a suggested fix if available.
Do not include live credentials, private repository contents or personal data.
If private reporting is unavailable, do not open a public issue or PR with sensitive
details; private reporting must be enabled before sending them.

Anwisa runs coding agents with broad filesystem and process permissions on the
operator's Mac. Review the rendered workflow, agent settings, trusted author list
and GitHub access before starting it. Use a separate reviewer identity and keep
credentials in the CLI's normal authentication store, never in render inputs,
source control, logs or reports. Do not execute outside contributors' instructions.

Install only a reviewed Anwisa pin and the pinned, patched Sortie build. Rendering
and validation do not start sessions. The [README](README.md) and
[installation guide](scripts/anwisa/mac/README.md) explain setup and updates.
