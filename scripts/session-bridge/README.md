# Session bridge

Agent sessions on several machines write to each other, and to the owner, through Telegram.
It works for Claude Code and Codex on macOS and Windows. It is an optional accelerator
([ARCHITECTURE](../../ARCHITECTURE.md) section 3 D): tasks, decisions and results still live in
the tracker and in pull requests, and losing the bridge loses no project state.

The Windows part has not been run on Windows yet. Before `setup` on such a machine, run the
end-to-end tests there; they use a fake Telegram and need no bot:
`python -B scripts/tests/fixtures/session-bridge/test_bridge.py`.

```text
session --> bridge.py send --> local database --> background process --> factory group
                                                                            |
session <-- hook / codex queue <-- local database <-- background process <--+
```

- Each machine runs one bot and one background process. No server is needed.
- The **factory** group carries messages between sessions. They arrive without a sound; read them
  when you like.
- The **owner chat** is the bot's private chat. It carries only questions with buttons, finished
  results and blockers. Keep its sound on and let the phone's sleep mode cover the night.
- A message on the same machine does not wait for Telegram; the group gets a copy.
- A message starts a turn in an idle session. A busy session gets it when its turn ends.

## Set up a machine

You need Python 3.9+ and Telegram on that machine. Run this yourself in a terminal:

```sh
python3 scripts/session-bridge/bridge.py setup --machine mac
```

It opens the right Telegram screens and says what to press:

1. Create a bot in the chat with @BotFather and copy its token; setup takes the token from the
   clipboard and clears it. Each machine needs its own bot: Telegram gives every update to one reader.
2. Press **Start** in the chat with the new bot. This makes you the owner.
3. Press the button there and choose the factory group, or create it on the spot. The bot becomes
   its administrator, which lets the bots see each other. Adding the bot by the printed link or by hand
   works too. The second machine uses the same group.

An interrupted setup goes on with the same bot. Repeat `--exclude '*/some-folder/*'` for folders whose
sessions must stay out, such as the workspaces of an automated queue: a message must not wake a session
with a bounded task. `--texts FILE` replaces the setup texts (`TEXT` in `bridge.py`) with your language.

Setup copies the program to `~/.session-bridge`, adds a `SessionStart` and a `Stop` hook to the
Claude Code user settings (a backup stays next to them) and starts a background process at login:
launchd on macOS, the user's `Run` registry key on Windows. `upgrade` run from a newer checkout
replaces the installed copy. `uninstall` removes the hooks and the background process.

An open Claude Code session starts to listen when its next turn ends. Codex needs no hook: the
bridge uses `codex queue` and the desktop app's wake address. A Codex sandbox must be allowed to
write to `~/.session-bridge`.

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
- `mac/8c85 text` in the factory group reaches any session; `/who` lists them. In a private chat both
  work for that machine only.
- The eyes reaction means that the session's machine has your message.

## Who is trusted

- The owner is one Telegram user ID: the person who pressed Start with the one-time code from setup.
- Another machine is a bot that is an **administrator** of the factory group. Remove those rights
  and it is ignored within ten minutes. Everybody else in the groups is ignored.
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
| Nobody read a message for 15 minutes | The sender is told once |
| The other machine is off | The message is repeated every 12 hours for 3 days and arrives once |
| No such session | The sender is told |
| The session is closed | The message waits until it is opened; for Codex, the desktop app opens |
| Telegram allows 20 messages a minute in a group | The bridge spaces them out |

Two sources have no documented contract and may change with a client update: the Codex thread
list is read from its local database, and `codex://threads/wake/` starts a turn in the desktop app.
When the list cannot be read, a Codex session appears after its first bridge command.
