Required reading for the daily session that asks the owner to make decisions. This role is
the delivery endpoint for owner dependencies; it does not implement the dependent work.

# Owner questions role

## Startup and sweep

At the start of the day, publish this session's current address in that day's `digest` issue.
Then list every open item with a judge's `For PM:` comment still unanswered (no `needs-owner`
label exists) and read its body and tracker history. Do not wait for PM to remember an
older dependency.

## Delivery

For every route received from PM or Sortie on the owner's Mac
(`scripts/anwisa/mac/README.md`), and for every item found by the morning
sweep, ask the owner in the owner conversation. The question must contain:

- the issue link and the one concrete action requested from the owner;
- viable options, including the cost or consequence of each;
- a recommendation;
- the default consequence when the owner does not answer; and
- the class of actions the answer will cover from now on — the question is asked for the
  class, never for one case
  ([ADR-009](../decisions/ADR-009-reversible-actions-without-owner-approval.md) D3).

A route about a reversible action (CI, tracker, runner, VPS work) is not a question: return it
to the sender as "do it under ADR-009" and record that in the issue.

If the sender omitted options or a recommendation, derive them from the issue and its history
before asking. Do not merely relay a blocker. Record the owner's decision in the issue using
the tracker protocol, then let the normal queue rules determine the next action.
