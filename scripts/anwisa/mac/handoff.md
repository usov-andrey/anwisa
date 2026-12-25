# Send work to Sortie

For an owner chat or another session in any project, there are two hand-over paths:

1. Write the issue and let the factory implement it.
2. Implement on `feature/issue-N`, show the result to the owner in the project's
   the target environment, and record the owner's acceptance in the issue. Push the
   code and create an open, non-draft PR whose body starts with `Closes #N`.
   The factory then carries the issue and code through its standard process to main.

In both cases, give the issue exactly one `## Acceptance` section containing one
`yaml` block accepted by the project's parser, type and area labels, and an open
milestone unless the project turns that off (see Project setup). Do not use `no-roadmap` or assign it to the owner.

From the consumer checkout, hand over with one command:

```sh
python3 @DIR@/send-to-work.py N --repo-root "$PWD"
```

Fix every reported error and repeat the same command. Success prints one line and then
your follow-up: a read-only check to repeat every 6 hours until a PR for the issue is
merged into the default branch after the send.
The factory chooses when to start; this command does not start a session. Sessions
never change factory state labels. The command leaves code and PRs untouched.

## Project setup

Add this line to the consumer checkout's `AGENTS.md` (and have its `CLAUDE.md`
include `@AGENTS.md` for Claude Code sessions):

```markdown
For task hand-over to Sortie, follow [the shared instruction](@DIR@/handoff.md).
```

Alternatively link to `scripts/anwisa/mac/handoff.md` in its pinned Anwisa docs.
Keep the session instruction here instead of copying a project-specific procedure.

The consumer supplies `.anwisa/handoff.json` with `acceptance_command`: an argv
array for its own acceptance parser adapter. It runs in the consumer checkout,
reads the complete issue body from stdin, and exits zero only when the consumer's
parser accepts its acceptance specification. Missing adapters fail closed. For example:

```json
{"acceptance_command": ["python3", "tools/check-issue-acceptance.py"]}
```

A project that keeps no milestones adds `"milestone_required": false`; hand-over then
accepts an issue without a milestone, while a milestone that is set must still be open and
`no-roadmap` stays refused. The key is a JSON boolean; missing means `true`.

Use the same parser as the consumer's issue intake. No consumer grammar is embedded
in Anwisa. Pass the checkout containing any session code; unnamed work on another
checkout cannot be inferred. Push before hand-over so the PR contains the code.
