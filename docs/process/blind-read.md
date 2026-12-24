# Blind frame reading

Class `class:readability-unchecked`. A fresh reader describes the action and
outcome visible in PR frames without knowing the issue or the intended explanation.
This complements child playtests; it does not replace them or the target game's live gates.

## Calling it

Run from an anwisa checkout. Requirements: PowerShell 7, Python 3, authenticated `gh`,
and authenticated Claude Code supporting `--safe-mode`, image stream input and structured
output. PNG frames need only Python's standard library. JPEG/WebP conversion uses Pillow
when installed, or macOS's built-in `sips` otherwise. Other platforms need Pillow for
non-PNG frames. Missing dependencies fail the run.

Sortie reviewer, using its temporary anwisa checkout (do this before comparing the frames with the issue):

```powershell
pwsh -NoProfile -File /tmp/anwisa/scripts/blind-read.ps1 -Repo owner/game -PRNumber 40 -RepoRoot /tmp/anwisa
```

No issue number, task brief, diff, worker claim, review session or resumed conversation
enters the reader. `-Model` optionally selects the reader model. The command supports `-TimeoutSeconds` (default 600).
Do not use an implementer/reviewer brief as `-BriefFile`: this optional parameter exists
for validating a supplied brief and accepts only the exact generated canonical text.

## Frames and isolation

The collector reads the PR body, all issue comments and all inline review comments,
including every page. The body comes first, then comments in creation order; images
within each document keep their order. Markdown images and HTML `img` elements are supported.
Before any download or reader starts, the collector compares this list with the kit's
body-only, ordered unique URL list (Markdown images, HTML `img`, bare image URLs and
GitHub `user-attachments` links, with HTML entities decoded). A mismatch refuses the
run without starting a reader, writing a receipt or posting a comment. Move comment
frames into the body, remove repeated images, and turn bare image links into labelled
Markdown/HTML frames. Publish attachments as release images, or remove non-image links
that the kit counts as frames. A comment-only frame list also refuses instead of
publishing evidence the kit cannot accept.
Use `before`/`after` (or their Russian equivalents) in each alt label, or in the nearest preceding Markdown
heading. An ambiguous or missing phase fails rather than inventing what the frame means.
URLs must use HTTPS. GitHub release download URLs, including private repositories, are
resolved through authenticated `gh api .../releases/tags/<tag>` and downloaded through
`gh api -H "Accept: application/octet-stream" .../releases/assets/<id>`. Only `gh` handles
credentials; Python never reads a token or forwards one to arbitrary hosts. Other hosts
must provide public downloads. GitHub `user-attachments` URLs are explicitly refused;
publish those frames as release assets first. A failed authenticated download fails the
run without falling back to an unauthenticated request.

The collector converts captures to PNG, strips textual/EXIF metadata, saves only
`01.png`, `02.png`, etc. in a disposable directory and sends the pixel data inline.
The exact brief contains fixed instructions plus numbered names and phases only.
Any other text fails validation before an agent starts, including body/issue prose,
"what the player should understand" lines, original filenames, URLs and captions.
The reader has no tools, MCP, skills, hooks, project context, memory or session persistence;
safe mode and an explicit system prompt prevent ambient Claude customizations.

## Result and provenance

The PR must identify its implementer with `rfg-implementer-session: <id>` or the marker
`agent-run: run=<id> role=worker` of the old launcher (since deleted; see tag `anwisa-2.x-final`).
Missing provenance fails closed. The reader gets a
new UUID session, checked against those IDs, and role `reader`, never `worker`.
The provider must return that requested session ID and two short strings.

The runner posts one `Blind-Read:` line with JSON consumed directly by a consumer kit's
`Test-ReadabilityEvidence`:

| Field | Source |
|---|---|
| `head` | Full PR head SHA checked again before publication |
| `frames` | Ordered array of URL strings, unchanged from the collected frames |
| `reader_session` | Actual requested UUID, matched against the provider's returned session |
| `role` | `reader` |
| `action` | Provider's nonempty `action` answer |
| `observed` | Provider's nonempty `outcome` answer |

Two following Markdown points, “What to do here” and “What happened”, repeat the
answers for humans (older comments used the Russian labels; nothing parses them). The JSON answers retain their original text. The local record under
`.state/blind-reads/<run_id>.json` retains `run_id`, full `{url, phase}` frame objects,
implementer IDs and the original `answer` object. Do not feed this collector-side provenance
back into the reader. `reader_session` is the same UUID as that record's `run_id`.

The kit predicate requires exactly the same ordered unique frame URLs in the PR body;
the producer enforces this before reading. The predicate rejects unaccepted heads, the implementer as reader,
worker roles, changed frame order and empty answers. No game receipt adapter is needed.
Older comments with `run_id`, frame objects and answers only outside JSON must be replaced
by a fresh independent read; do not rewrite them into accepted evidence.

`scripts/tests/blind-read.tests.ps1` exercises the comment posted by the production
reader with fixture input. `scripts/tests/pr-body-check.tests.ps1` uses synthetic consumer
predicates to exercise the call into the consumer and tests carry-over against real Git
ancestry.

## Delivery to Sortie

The producer is loaded from the controller-pinned anwisa checkout, not the game's kit pin.
After this change merges and supplier main passes its delivery checks, the operator's
install update (`install-update.py --install`) advances that checkout and its render receipt. Workers never edit the
live pinned clone. Confirm the install's `anwisa_pin` includes this schema fix, then repeat the read
on the current game head and run the pinned `pr-body-check.ps1` with the actual comments.
A consumer's predicate needs no code change or kit sync for this schema fix. Schema acceptance
does not establish that the player understood the scene.

No frames: prints `nothing to read`, starts no agent and posts no comment. No live-check
gate is made green. If the head changes during reading, save the old-head result locally
and refuse publication. After a later push, a read of the same ordered frames at an earlier
head counts when the consumer's `Test-ReadabilityEvidence` declares `-AcceptHead` and
`scripts/pr-body-check.ps1` finds that head is an ancestor of the PR head and every changed
path matches the consumer's `gateSets.prBody.liveCheck.carryOver` patterns.
An omitted or empty list authorizes no changed paths.
