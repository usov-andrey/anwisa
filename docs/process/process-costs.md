# Costs caused by process rules

When an analysis session, reviewer or dot finds a cost caused by one of our process rules,
the finder records it as a separate **closed issue in anwisa**, labelled `process-cost`,
and a native sub-issue of the issue that introduced the rule. Do not add `anwisa:sortie` or
`status:*` labels: this is an accounting receipt, excluded from the PM's untriaged list and
dot's queue. Use a separate receipt rather than the repair task, whose single parent may
already be an umbrella. Use the parent relation, not blocked-by: Sortie does not dispatch
blocked tasks. The body contains this table:

| repo | PR | review (UTC) | kind |
|---|---|---|---|
| owner/project | 123 | 2026-10-22T17:00:28Z | body-only |

`body-only` means the review's only finding came from the rule; `mixed` means it also had
a code finding. Discovery and classification are manual. The report only consumes receipts.

`scripts/anwisa/mac/runs-report.py` reads all labelled anwisa issues, including closed ones,
their native parents, the table, PR closing references and the exact CHANGES_REQUESTED review.
It joins that timestamp to one review session and the next implementer session of the same
task in the corresponding install's read-only database. Those sessions move to
`process rules → owner/repo#parent` in task totals and run rows; overall totals stay intact.
The process section shows returns, exact seconds and tokens, session ids and CI run ids.
CI belongs to a session when created during it for that PR or its branch; unavailable CI
is `unknown`. Repeated receipts cannot charge a session twice. Mixed rows are listed without
reallocation. Missing parents/tables/PRs and ambiguous or incomplete joins produce named
warnings, leave task totals intact, and do not stop the report.

The default window is the last 24 hours. Historical reports accept `--since` (inclusive) and
`--until` (exclusive), both UTC ISO timestamps. Session costs belong wholly to the window
containing their completion, even when the pair crosses a boundary. All history is read for
matching; only sessions completed inside the window enter its totals. Run one install per
repository, or pass all three installs to obtain a combined report. The Mac controller copies
the template (including `process_costs.py` and dot policy) to live installs; workers do not
mutate them. The next watchdog report consumes the receipts without a separate collection job.
