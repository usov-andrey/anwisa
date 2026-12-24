#!/usr/bin/env python3
"""Deny common process-name and process-search stop commands in Claude tools."""
import json
from pathlib import Path
import re
import sys
import tempfile

# Recognize command words at shell boundaries, including common wrappers.
START = r'(?:^|[;&|({`\n])\s*(?:(?:command|exec|sudo|time|nohup|builtin|do|then|else)\s+)*'
PATH = r'(?:[^\s;&|(){}\'"`]+/)?'
END = r'(?=$|[\s;&|(){}\'"`])'
DIRECT = re.compile(START + r'[\'"]?' + PATH + r'(?:pkill|killall)[\'"]?' + END, re.I)
KILL = r'[\'"]?' + PATH + r'kill[\'"]?' + END
KILL_SEARCH = re.compile(START + KILL + r'[^;&|\n]*?(?:\$\(|`)\s*' + PATH + r'pgrep' + END, re.I)
XARGS_OPTIONS = r'(?:-(?:[EIJLnPRSs]\s+[^\s;&|]+|[^\s;&|]+)\s+)*'
XARGS_KILL = re.compile(START + PATH + r'xargs\s+' + XARGS_OPTIONS + KILL, re.I)
STOP = r'(?:Stop-Process|spps|kill)'
STOP_NAME = re.compile(START + STOP + r'\s+[^;&|\n]*?(?<!\S)-Name\b', re.I)
STOP_PIPE = re.compile(START + r'(?:Get-Process|gps|ps)(?=\s|\|)'
                       r'[^;\n]*?\|\s*' + STOP + END, re.I)
REASON = ('Stop only a process you started by its recorded PID ($! or a PID file), '
          'or a process group you created by its recorded PGID.')


def main():
    try:
        event = json.load(sys.stdin)
    except ValueError:
        return
    command = (event.get('tool_input') or {}).get('command')
    if isinstance(command, str) and any(pattern.search(command) for pattern in
                                       (DIRECT, KILL_SEARCH, XARGS_KILL, STOP_NAME, STOP_PIPE)):
        json.dump({'hookSpecificOutput': {'hookEventName': 'PreToolUse', 'permissionDecision': 'deny',
                                          'permissionDecisionReason': REASON}}, sys.stdout)


def refresh_managed_settings(path):
    """Upgrade the previous generated copy in an existing worktree."""
    if path.is_symlink() or path.parent.is_symlink() or not path.is_file():
        return
    rendered = Path(__file__).with_name('claude-settings.json').read_text(encoding='utf-8')
    old = json.loads(rendered)
    hooks = old['hooks']['PreToolUse'][0]['hooks']
    legacy_hooks = [hook for hook in hooks if not hook['command'].endswith('/process-stop-guard.py')]
    if hooks == legacy_hooks:
        return
    hooks[:] = legacy_hooks
    try:
        settings = json.loads(path.read_text(encoding='utf-8'))
    except (UnicodeError, ValueError):
        return
    if settings != old:
        return  # Only replace the previous generated settings, preserving custom copies.
    with tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', dir=path.parent, delete=False) as stream:
        scratch = Path(stream.name)
        try:
            stream.write(rendered)
            stream.close()
            scratch.replace(path)
        finally:
            scratch.unlink(missing_ok=True)


if __name__ == '__main__':
    if sys.argv[1:] == ['--refresh-workspace-settings']:
        refresh_managed_settings(Path('.claude/settings.local.json'))
    else:
        main()
