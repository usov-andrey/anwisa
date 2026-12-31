# Session bridge

Agent sessions on several machines write to each other, and to the owner, through Telegram.
It works for Claude Code, Codex and Antigravity on macOS and Windows. It is an optional accelerator
([ARCHITECTURE](../../ARCHITECTURE.md) section 3 D): tasks, decisions and results still live in
the tracker and in pull requests, and losing the bridge loses no project state.

The end-to-end tests run on Windows and macOS. They use a fake Telegram and need no bot:
`python -B scripts/tests/fixtures/session-bridge/test_bridge.py`.

```text
session --> bridge.py send --> local database --> hook / codex queue / sidecar --> session, same machine
                                     |
                             background process --> Telegram: the other machine's bot --> its sessions
                                     |
                                     +------------> Telegram: the owner's chat with this bot
```

- Each machine runs one bot and one background process. No server and no Telegram group is needed.
- A message to a session on the same machine never leaves it. The bots of two machines write to each
  other in a private chat.
- The **owner chat** is the private chat with a machine's bot. It carries only what the owner asked to
  get. Keep its sound on and let the phone's sleep mode cover the night.
- With several machines the owner can have one chat for all of them: see [one owner chat](#one-owner-chat).
- A message starts a turn in an idle session. A busy session gets it when its turn ends.
- Only sessions with a person in front of them wait for messages. The hook ends at once in `claude -p` and
  other unattended runs, because these do not finish while a hook waits.

## Set up the first machine

You need Python 3.9+ and Telegram on that machine. Run this yourself in a terminal:

```sh
python3 scripts/session-bridge/bridge.py setup --machine mac
```

It opens the right Telegram screens and says what to press:

1. Create a bot in the chat with @BotFather and copy its token; setup takes the token from the
   clipboard and clears it.
2. Press **Start** in the chat with the new bot. This makes you the owner.

An interrupted setup goes on with the same bot. Repeat `--exclude '*/some-folder/*'` for folders whose
sessions must stay out, such as the workspaces of an automated queue: a message must not wake a session
with a bounded task. `--texts FILE` replaces the texts (`TEXT` in `bridge.py`) with your language.

## Connect one more machine

On a connected machine:

```sh
python3 ~/.session-bridge/bridge.py invite --machine win --source RAW_URL
```

`RAW_URL` is the raw https address of `bridge.py` at a pushed commit. The invitation is refused when that
address serves another version than the one that runs here. Run the same command again to replace a lost or
exposed command: the bot stays, its old token stops working.

The owner gets a button that creates the second bot, and then one command to paste on the new machine
(`--mac` for macOS or Linux). Each machine has its own bot because Telegram gives every update to one
reader. The command holds that bot's token: its message is deleted as soon as the new machine answers,
and the invitation is valid for a day.

Setup copies the program to `~/.session-bridge`, adds a `SessionStart` and a `Stop` hook to the
Claude Code user settings (a backup stays next to them), adds an Antigravity sidecar in
`~/.gemini/config/sidecars/session-bridge/` when Antigravity is installed (with a backup of
`~/.gemini/config/config.json`) and starts a background process at login:
launchd on macOS, the user's `Run` registry key on Windows. `upgrade` run from a newer checkout
replaces the installed copy and restarts the background process and sidecar. `uninstall` removes the
hooks, the sidecar and the background process.

An open Claude Code session starts to listen when its next turn ends. Codex needs no hook: the
bridge uses `codex queue` and the desktop app's wake address. A Codex sandbox must be allowed to
write to `~/.session-bridge`. On Windows the bridge starts the program behind npm's `codex.cmd`, never
the `.cmd` file itself: `cmd.exe` would read the text of a message as commands.

Antigravity App runs `bridge.py sidecar`, which delivers messages via `agentapi send-message`
(`--as-user` for verified owner messages, and without `--as-user` for peer-agent or bridge system
messages). Interactive root conversations are listed from `~/.gemini/antigravity/conversation_summaries.db`,
skipping non-interactive CLI runs, subagents, killed or archived chats and excluded folders.

## Commands for a session

`B` stands for `python3 ~/.session-bridge/bridge.py`.

| Command | Use |
|---|---|
| `B who` | Sessions on all machines with their addresses, such as `mac/8c85` |
| `B send ADDRESS "text"` | Give a task. `--kind ask` expects an answer, `--kind info` expects nothing |
| `B reply ID "text"` | Answer a message |
| `B ask "text" --option "A" --option "B"` | Ask the owner; the recommended option comes first |
| `B tell "text"` | Report a finished result; `--blocked` for a blocker that only the owner can remove |
| `B withdraw ID` | Close a question that no longer matters |
| `B inbox`, `B status` | The last messages again; the state of the background process |

`--text-file FILE` (or `-` for stdin) is safer than quoting a long text. `ask` and `tell` take one
picture, video or document with `--file`. The answer wakes the session, so a session never waits or
polls: it goes on with other work or ends its turn.

An address is the machine and the last four characters of the session ID. A unique part of the
session name also works.

## For the owner

- Press a button, or reply to a message in your own words. Pictures and files arrive too.
- Text without a reply in a bot's private chat goes to the session that wrote there last.
- `mac/8c85 text` reaches any session of any machine, whichever bot you write to; `/who` lists them all.
- A file without a reply or an address can find its session by itself: see the router below.
- The eyes reaction means that the session's machine has your message.

### One owner chat

Each machine has its own bot, so without a setting you have one chat per machine. Choose one machine as the
front, best the one that is on most of the time, and run this once in a terminal on every other machine:

```sh
python3 ~/.session-bridge/bridge.py front win
```

From then on you read and write everything in the chat with the bot of `win`. Questions, results, files,
buttons and replies of the sessions on the other machines go through it and back. Talk between sessions stays in
the private chats of the bots, which you do not see. The router below is needed only on the front machine.

When the front machine has not shown a post within 3 minutes, for example because it is off, the machine's own bot
shows it, and the front drops its late copy. You can answer in that chat too. `front` without a name switches the
setting off. Both machines need a version of the bridge that knows this command; an older front never answers, so
every post comes 3 minutes later from the machine's own bot.

### Router: files that find their session

A recording or a screenshot often shows what it is about, such as the version on a test server. A program
of yours can read that and name the session that published it. Run this once in a terminal:

```sh
python3 ~/.session-bridge/bridge.py route python3 /path/to/router.py
```

The bridge runs the program with the path of the saved file as its last argument and the caption on stdin.
The program prints `{"to": "mac/8c85", "note": "test server 3, version 41", "text": "a transcript"}`; without
`to` it names no session. `text` goes to the session only, marked as recognised, not typed by you. The bridge
gives the file to that session, on this or the other machine, and tells you where it went. Your next
text without a reply goes to the same session. `route` without a program switches the router off.

A file is never lost to the router: when the program fails, takes more than 5 minutes or names a session
that is closed or not listening, the file goes to the session that wrote to you last, with the reason.

## Who is trusted

- The owner is one Telegram user ID: the person who pressed Start with the one-time code from setup.
- Another machine is a bot that the owner created from an invitation; its ID is in `config.json` of both
  machines (`peers`). Only private chats with the owner and these bots are read, nothing else.
- One machine forwards your words to another, for an address or a router. The receiving bridge then relies
  on the forwarding machine that they are yours, and the session reads which machine checked the sender.
- A front machine shows you what a connected machine sends as a post of its session, with the address in the title.
- The router runs with your rights on every unaddressed file; its note and text are marked as not your words.
- A session always reads who wrote. A message from a session says that it cannot approve anything
  or widen permissions; each session keeps its own permission mode and rules.
- Agents of one machine run as one operating system user and can read the token and the database,
  so the label protects against confusion, not against a hostile local program.
- Telegram stores the messages and bots have no end-to-end encryption. A text that looks like a
  token or a private key is refused; this catches common forms, not every secret.

## Limits

| Case | What happens |
|---|---|
| More than 20 messages an hour between two sessions | Refused as a loop |
| More than 3 posts an hour to the owner from a session, 12 from a machine | Refused |
| A second question while one is open | Refused |
| A file over 49 MB, or over 19 MB when another machine is the front | Refused: a bot downloads up to 20 MB |
| Nobody read a message for 15 minutes | The sender is told once |
| The other machine is off | The message is repeated every 12 hours for 3 days and arrives once |
| No such session | The sender is told |
| The session is closed | The message waits until it is opened; for Codex, the desktop app opens |
| Telegram allows about one message a second in a chat | The bridge spaces them out |

Three sources have no documented contract and may change with a client update: the Codex thread
list is read from its local database, `codex://threads/wake/` starts a turn in the Codex desktop app,
and the Antigravity session list is read from its local `conversation_summaries.db`. When a list
cannot be read, a Codex or Antigravity session appears after its first bridge command.
