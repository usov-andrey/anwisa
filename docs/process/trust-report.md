# Weekly trust numbers

The weekly report uses data already collected by the pipeline to track owner defects, profile
events and review rounds.

```
trust-report.py --install /tmp/example-install --days 7
```

`--repo owner/name` names the target repository; without it the report takes the `repo` of the
install's `render-inputs.json`.

The renderer installs `trust-report.py` next to `runs-report.py`. The default window is the
seven days that end at 00:00 UTC today. `--since` (inclusive) and `--until` (exclusive) replay
any UTC window. GitHub data is read in one pass: one defect query, the pull request search
with change requests, check runs in batches of ten heads, and the status history of each
reviewed head. A report makes at most 200 gh calls, because the quota is shared with the
Sortie loops. The data is cached in
`.state/trust-report/<until date>.json` next to the script, so a rerun of the same window
makes no calls. Older cache versions are fetched once to capture source and class information.
When a page or call limit cuts a pass short, the report prints an
`Incomplete:` line. The output contains numbers and links only.

This change does not schedule the report. The observer adds the Monday run to its own check.

## The numbers

1. **Owner defects and regressions among them.** These are issues labelled `type:defect` and
   `found-by:owner` that were opened in the window. A regression is something that worked and
   was specified, and is now broken. Such an issue carries `class:regression`. The observer or
   the PM pass sets the label while analysing the defect. The row counts regressions, defects
   with another `class:*` label only, and defects with no `class:*` label. The links identify
   owner defects waiting for analysis.
2. **Share found by the owner.** Owner defects divided by `type:defect` issues opened in the
   window with a `found-by:*` label. The row counts missing sources separately, and the links
   identify those issues. The pipeline earns trust as the share falls while the owner keeps playing.
3. **Change requests on a red form.** These are CHANGES_REQUESTED reviews by trusted reviewers,
   submitted in the window, where at least one form context was red on the reviewed head
   (`commit_id`) at review time. The form contexts are `pr-body`, `new-tests-check`,
   `linked-issue`. The retired `roadmap-link` context is ignored. The trusted reviewers come from `--reviewer`
   or the install's `trusted_authors`; with neither, the report stops instead of guessing accounts.
   The report reads both check runs and commit statuses for the head. `pr-body` is a check run.
   The other two are also published as commit statuses, and a status re-run on the same head
   replaces the latest state. A context counts as red when, at review time, its latest completed
   check run or its latest status was red. Red means failure, error, timed out, action required
   or startup failure. A pending status that replaces an older failure is not red. Once a review
   gate returns PRs with a red form to the implementer before review, this number should be 0.
4. **Profile event counts per merged PR.** An external profile can declare an event file,
   display label, unit and limit through its `trust_counts` hook.

The three review-round numbers follow any profile rows. All three use the trusted reviewers
from number 3.

- **Change requests per merged PR.** The cohort is PRs merged in the window. Count each
  CHANGES_REQUESTED review over the PR's whole life, including reviews before the window.
  The row gives the median, mean, largest count, and shares with zero, one, or at least two
  change requests. Links show PRs with three or more and their counts.
- **Change requests on a red code check.** The cohort is CHANGES_REQUESTED reviews submitted
  in the window. Every context except the three form contexts, `review-required` and
  `anwisa/review-required` counts. Use the latest completed check run and latest status of
  each context at review time, with the same red conclusions as number 3. A review counts
  once if any code context was red. Each red context also gets its own review count. The
  share is among reviews whose head and check history are known. It should fall toward zero
  once red code checks send PRs back to the implementer before review.
- **Repeat change requests on the same head.** A CHANGES_REQUESTED review submitted in the
  window counts when the same reviewer had already requested changes on the same PR and SHA.
  The earlier review can predate the window. The share is among reviews that can be classified.
  Links show PRs with confirmed repeats and their counts. This share should fall toward zero
  once a review cannot repeat on an unchanged head.

The merged PR distribution uses PRs with complete review histories. An incomplete history
can still prove that a PR had at least three change requests or that a review was a repeat.
Rows show unknown totals or classifications separately. Unread PR candidates can contain merged
PRs or reviews in the window. Unread review records can include reviews outside the window or
from other accounts.

## Reading the numbers

An install's baselines are its own data and are not kept here; compare a week only with earlier
reports of the same install and window length.

Number 2 depends on the window edge: the window is UTC days, so a defect opened late on the last
day, or one that falls on the other side of the edge in the owner's local time zone, moves
between weeks. A hand count that does not record its cut-off can differ from the report by one
such defect.

Number 3 is a proxy, and narrower than a hand reading of review findings. Many form findings are
found by the reviewer alone, such as the New tests answers and the frame captions for Blind-Read,
and no form context checks them. The proxy counts reviews on a head that had a form context red,
whatever else the review found. Historical counts made before `roadmap-link` was retired include
that context; current reports exclude it.

Number 4 counts each issue once, whatever the number of its merged PRs, and reports merged PRs
without an issue (pin bumps, docs branches) apart.
