#!/usr/bin/env python3
"""PreToolUse hook: an agent never takes the owner's focus after an app opens.

The owner works on the same Mac. Implementers raised an app again and again (osascript activate,
set frontmost, AXRaise, loops of them). Opening an app (one focus change) stays allowed, and so
does reading which app is in front. render.py names the apps whose `open -a` re-activates a
running instance, and why: the profiles' focus_patterns hook. Without such apps only the generic checks apply.
"""
import json
import re
import sys

# A command word: start of a line or after a shell separator, a subshell or a keyword.
START = r'(?:^|[;&|(`\n]|\$\(|\b(?:do|then|else|xargs|exec|time)\s)\s*'
OSASCRIPT = re.compile(START + r'(?:\S*/)?osascript\b', re.M)
# AppleScript and JXA: tell application X to activate, app.activate(), set frontmost, AXRaise.
GRAB = re.compile(r'\bactivate\b|\bset\s+frontmost\b|\.frontmost\s*=|\bAXRaise\b', re.I)
FOCUS = json.loads(r'@FOCUS_JSON@')
# `open -a/-b <app>` without -n (a new instance) or -g (stay behind) re-activates a running app.
# With no app named, (?!) matches nothing.
OPEN_APP = re.compile(START + r'open\s+((?:[^;&|\n]*?\s)?-[ab]\s+[^;&|\n]*?(?:' +
                      ('|'.join('(?:' + app + ')' for app in FOCUS['open_apps']) or '(?!)') + r')[^;&|\n]*)',
                      re.I | re.M)

OPEN_RUNNING = ', or open -a of a running ' + ' or '.join(FOCUS['apps']) if FOCUS['apps'] else ''
REASON = ' '.join(['Focus is never taken after an app opens: no osascript activate, set frontmost, AXRaise' +
                   OPEN_RUNNING + ', and no loops of them.', *FOCUS['reasons'], 'Reading the front app is fine.'])


def grabs_focus(command):
    if OSASCRIPT.search(command) and GRAB.search(command):
        return True
    for match in OPEN_APP.finditer(command):
        flags = re.findall(r'(?:^|\s)-([A-Za-z]+)', match.group(1).split('--args')[0])
        if not any('n' in flag or 'g' in flag for flag in flags):
            return True
    return False


def main():
    try:
        event = json.load(sys.stdin)
    except ValueError:
        return 0
    command = (event.get('tool_input') or {}).get('command')
    if isinstance(command, str) and grabs_focus(command):
        json.dump({'hookSpecificOutput': {'hookEventName': 'PreToolUse', 'permissionDecision': 'deny',
                                          'permissionDecisionReason': REASON}}, sys.stdout)
    return 0


if __name__ == '__main__':
    sys.exit(main())
