# Owner decisions and the review "question" verdict

1. An "audit + owner decisions" outcome lives in the issue, without a PR. Never require a PR for it.
2. Disagreeing with a recorded owner decision is not a PR block: file a separate question issue
   (no `needs-owner` label, the PM takes it to the owner) and rule on the PR by
   everything else.
3. Any agent may correct errors of fact; nobody but the owner touches the decisions section.

Verdict **question** = neither approve nor request-changes, "the owner must answer": a COMMENTED
review posted with `scripts/gh-reviewer.ps1 -Action comment -QuestionIssue <N>` (N = the open
question issue; the script refuses a closed or missing one and emits the `review-question: <N>` line,
read by `scripts/lib/review-verdict.ps1`). It never approves or blocks by itself: it does not
block the PR unless the question concerns the changed code, in which case also
`CHANGES_REQUESTED`.

