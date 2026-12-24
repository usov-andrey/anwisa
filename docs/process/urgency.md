# Urgency labels

Mark something urgent only when a linked owner consent or an owner request for immediate
priority authorizes it: urgency takes the reserved runner and preempts CI time from every
other task, so it is not an agent's call.

- Urgent = exactly two labels: `priority:expedite` and `conveyor-blocker`. They give the
  `expedite` runner and CI preemption (`scripts/lib/expedite.ps1`, `verify.yml` `runs-on`,
  `expedite.yml`, `judgment-route.ps1`; `expedite.tests.ps1` checks the lists match). (Historical reference: tag `anwisa-2.x-final`.)
- `priority:expedite`: only with the owner's consent or request, with a link to it in a
  comment. No agent sets it on its own.
- `conveyor-blocker`: only while the whole conveyor stands; the fact is recorded in the issue.
- `wave:0` was queue order in the retired loop (tag `anwisa-2.x-final`). It gives no `expedite` runner, no
  preemption, and `expedite.ps1 -Sync` never turns it into `priority:expedite`.
- Reviewer: `priority:expedite` with neither a linked owner consent nor a linked owner
  request for immediate priority is a finding.
