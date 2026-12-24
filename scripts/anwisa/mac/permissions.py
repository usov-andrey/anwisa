#!/usr/bin/env python3
"""Say in one line when bin/sortie lacks a macOS permission it had before an install update.

install-update.py runs --before and --after around an update. check.sh runs --recheck, which looks
again only while the last answer was a loss or no answer, so the line goes once the owner repeats
the grant; --show prints what bin/sortie has now. Reading only: TCCAccessPreflight shows no dialog and changes no permission.

macOS answers this question only to a process that runs under bin/sortie: tccd refuses any other
caller, and TCC.db needs Full Disk Access. So the installed binary runs for a moment as its own
responsible process (own-process.py, as start-sortie.sh does), on an offline scratch workflow whose
only hook asks and then holds the session. It contacts no tracker and starts no agent.
"""
import ctypes
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import time

DIR = Path(os.path.abspath(__file__)).parent
STATE = DIR / '.watchdog/permissions.json'
SECONDS = 20
# TCC service -> its name in System Settings > Privacy & Security.
SERVICES = {'AudioCapture': 'System Audio Recording', 'ScreenCapture': 'Screen Recording',
            'Accessibility': 'Accessibility', 'ListenEvent': 'Input Monitoring',
            'Microphone': 'Microphone', 'SystemPolicyAllFiles': 'Full Disk Access'}
WORKFLOW = '''---
tracker: {{kind: file, active_states: [Open], terminal_states: [Closed]}}
file: {{path: {issues}}}
agent: {{kind: mock, max_turns: 1}}
workspace: {{root: {root}}}
db_path: {db}
polling: {{interval_ms: 60000}}
hooks: {{before_run: {hook}}}
---
None
'''


def read(target):
    """The hook: ask macOS about the process this one runs under."""
    foundation = ctypes.CDLL('/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation')
    tcc = ctypes.CDLL('/System/Library/PrivateFrameworks/TCC.framework/TCC')
    foundation.CFStringCreateWithCString.restype = ctypes.c_void_p
    foundation.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
    tcc.TCCAccessPreflight.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    utf8 = 0x08000100
    granted = [name for name in SERVICES if tcc.TCCAccessPreflight(  # 0 granted, 1 denied, 2 not decided
        foundation.CFStringCreateWithCString(None, b'kTCCService' + name.encode(), utf8), None) == 0]
    partial = target.with_suffix('.part')
    partial.write_text(json.dumps(granted))
    os.replace(partial, target)


def granted():
    """Permissions a session of the installed bin/sortie has now, or None without an answer."""
    with tempfile.TemporaryDirectory(prefix='sortie-permissions-', ignore_cleanup_errors=True) as scratch:
        work = Path(scratch)
        answer, issues, workflow = work / 'granted.json', work / 'issues.json', work / 'WORKFLOW.md'
        issues.write_text(json.dumps([{'id': '1', 'identifier': 'P-1', 'title': 'permissions', 'state': 'Open'}]))
        hook = shlex.join([sys.executable, '-B', str(DIR / 'permissions.py'), '--read', str(answer)]) + '; exit 75'
        workflow.write_text(WORKFLOW.format(issues=json.dumps(str(issues)), root=json.dumps(str(work / 'w')),
                                            db=json.dumps(str(work / 'sortie.db')), hook=json.dumps(hook)))
        # SORTIE_* variables override workflow fields and carry the GitHub token.
        environment = {k: v for k, v in os.environ.items() if not k.startswith('SORTIE_')}
        process = subprocess.Popen(
            [sys.executable, '-B', str(DIR / 'own-process.py'), str(DIR / 'bin/sortie'), '--port', '0', str(workflow)],
            cwd=work, env=environment, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            deadline = time.monotonic() + SECONDS
            while not answer.exists() and process.poll() is None and time.monotonic() < deadline:
                time.sleep(0.1)
            return set(json.loads(answer.read_text())) if answer.exists() else None
        finally:
            process.terminate()
            try:
                process.wait(10)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


def main(mode):
    try:
        state = json.loads(STATE.read_text())
    except (OSError, ValueError):
        state = {'had': [], 'recheck': False}
    if mode == '--recheck' and not state['recheck']:
        return
    now = granted()
    if mode == '--show':
        print('macOS permissions of bin/sortie: ' + (
            'no answer' if now is None else ', '.join(SERVICES[name] for name in SERVICES if name in now) or 'none'))
        return
    # A loss the owner has not repaired yet stays known through the next update.
    had = set(state['had']) | (now or set())
    lost = [SERVICES[name] for name in SERVICES if name in had and name not in (now or ())]
    STATE.parent.mkdir(exist_ok=True)
    partial = STATE.with_suffix('.part')
    partial.write_text(json.dumps({'had': sorted(had), 'recheck': bool(lost)}) + '\n')
    os.replace(partial, STATE)
    if mode == '--before' or not lost:
        return
    print('macOS permissions: ' + (
        'not checked after the update, bin/sortie had ' + ', '.join(lost) if now is None else
        'bin/sortie lost ' + ', '.join(lost) + '; the owner grants it again, see "macOS permissions" in the Mac README'))


if __name__ == '__main__':
    if sys.argv[1:2] == ['--read']:
        read(Path(sys.argv[2]))
    elif sys.argv[1:] in (['--before'], ['--after'], ['--recheck'], ['--show']):
        main(sys.argv[1])
    else:
        sys.exit('usage: permissions.py --before | --after | --recheck | --show')
