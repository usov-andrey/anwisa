# First run on a repository

For a maintainer who has finished the [Quickstart](../../README.md#quickstart) and wants the
factory to do something useful. `scripts/anwisa/first-run.py` scans the repository, writes a plan
of three to seven improvements, and files the ones you agree to as queue issues.

## 1. Plan

```text
python3 scripts/anwisa/first-run.py plan --checkout <install>/repo --output build/first-run
```

It needs Claude Code and takes minutes, not seconds. The scan runs in a throwaway clone of the
checkout's HEAD that has no remote, and the agent is told to change nothing outside it. The session
has a shell there and the project's own checks run on your machine. Credential variables are
removed from its environment, except Claude Code's own (`ANTHROPIC_*`, `CLAUDE_*`), and logins
stored on the Mac stay within reach: scan only code you would run yourself.

- The scope is refused above 15,000 source lines, about what one session can read in full.
  The refusal lists the largest directories. Narrow it with `--scope src` or `--exclude vendor`
  (both repeatable), or raise `--max-lines`.
- `build/first-run/plan.md` has the checks that exist and their results, then the recommendations,
  most useful first. Each one names its evidence as file and line, acceptance criteria and size.
- A plan is refused when it cites a file or line that is not in the scanned commit.

## 2. Agree

```text
python3 scripts/anwisa/first-run.py queue --plan build/first-run/plan.json --install <install>
```

The command prints the plan and waits for `yes`. After that, agents implement, review and merge
without asking again (with `merge: owner`, below, they stop before the merge), so read the
acceptance criteria first. `--only 1,3` queues a part of the plan; `--yes` replaces the question in
a script. Repeating the command files no duplicates.

Missing checks are queued before the changes that need them, and dependencies become native
blocked-by relations. Set `admission.wip_limit` to 1 in the install inputs to have the tasks
done strictly one after another.

## 3. Make the review binding

On the target's `main`, require the check `anwisa/review-required` with the reviewer App as its
source, next to your CI checks, and apply the rule to administrators. GitHub then refuses a merge
without that App's approval of the exact commit, whoever starts it. GitHub does not offer branch
protection for private repositories on every plan. Without it Sortie still merges only a task its
reviewer handed off with green checks, but nothing stops a merge made outside Sortie.

## 4. Watch

Start Sortie with `<install>/start-sortie.sh start` and stop it with `stop`. Each issue goes through
an implementer session, the repository's CI and an independent review before Sortie merges it. An issue
labelled `anwisa:sortie-stuck` waits for you; its last comment says why.

## Work overnight, merge in the morning

Set `merge` to `owner` in the install inputs when nobody but a person may merge. Implementation,
CI, independent review and rework stay the same; Sortie leaves the approved pull request open. In
the morning list what the reviewer App approved at its current commit, read it and merge it on
GitHub:

```text
gh pr list --repo <owner>/<repo> --json number,title,statusCheckRollup --jq '.[]
  | select(any(.statusCheckRollup[]; .name == "anwisa/review-required" and .conclusion == "SUCCESS"))
  | "\(.number) \(.title)"'
```

GitHub's `review:approved` search does not prove an approval of the current commit.

After your merge Sortie marks the issue done, if it is running. Keep the Mac awake and online
overnight. At a subscription's usage limit new sessions do not start. When the agent reports the
reset time, Sortie waits for it; otherwise it retries at most five minutes apart.

## Use one subscription

By default Claude Code implements and Codex reviews. To run on Claude Code alone, give the
reviewer a different model of the same provider in the install inputs:

```json
"rules": {
  "implement": {"agent": "claude-code", "model": "claude-sonnet-5-6"},
  "review": {"agent": "claude-code", "model": "claude-opus-5-5"},
  "decide": {"agent": "claude-code", "model": "claude-opus-5-5"},
  "audit": {"agent": "claude-code", "model": "claude-opus-5-5"}
}
```

The review is still a new session with its own prompt, model and GitHub identity. It is less
independent than a reviewer from another vendor, and `check.sh` says so.
