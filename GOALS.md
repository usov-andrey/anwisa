# GOALS.md — anwisa

> **Goals and KR are suspended.** They are not working;
> no measured source exists after the move to Sortie, and work proceeds without them.
> They will be redesigned from scratch in version 4.0.
> The text below is historical, not an active requirement.

Canon: [docs/process/goals.md](docs/process/goals.md).

## Goal

Three goals in priority order (see Revision):
1. **Conveyor downtime — to zero.** Downtime caused by the owner, when the owner does not
   launch the dispatcher because of token limits, does not count.
2. **Token consumption goes down.**
3. **The conveyor improves and speeds itself up.**

## Metric

1. **Downtime** — minutes per shift while the dispatcher session is running but the conveyor is idle:
   a tick gap >20 min or 0 live agents with a non-empty next queue. Time without a
   running dispatcher session does not count. Now: `max_tick_gap_min` and
   `pct_zero_agents_*` in the archived shift-velocity CSV; live measurement — monitoring.
2. **Tokens** — tokens per merged PR and per worked hour
   (Sortie runs report, `scripts/anwisa/mac/runs-report.py`).
3. **Self-acceleration** — the former KRs per worked hour: KR-1 merged PRs, KR-2 median
   lead time, KR-3 time with ≥N agents. Source — the archived shift-velocity CSV
   (archive: tag `anwisa-2.x-final`), rules `docs/process/goals.md`.

KR-1 uses all factory repositories from the owner's explicit assignment and the `merged_prs` field.

## Current value

Date: 2026-10-03
Update cadence: 7 days

KR source: the archived shift-velocity CSV, last row; downtime — field
`max_tick_gap_min`, share of time without agents — `pct_zero_agents_lower_estimate`.
The first goal is not met: night-time downtime.
Tokens: the baseline is unusable, a new one is pending.

## Period target

1. Downtime caused by the conveyor — 0 minutes per shift; every gap >20 min is a
   `conveyor-blocker` task, it goes before target-project tasks, and the anwisa pause does not apply to it.
2. Tokens per merged PR — below last week.
3. KR-1…KR-3 per worked hour — better than last week.

## Revision

Only the owner changes it. The order is the priority: when two goals conflict, the earlier one
wins. Downtime comes first (downtime the owner causes by not launching the dispatcher because of
token limits does not count), token consumption second, self-acceleration of the conveyor third.

## What moves the metric now

- One table of cycle moves: no duplicate PRs and no idle slots (goal 1).
- Red-main rules apply only to a repository that runs a main check; without one there is no
  red signal to act on, and stopping work idles the conveyor (goal 1).
- An honest measurement of cost, speed and quality, baseline from history (goals 2 and 3).
