#!/usr/bin/env python3
"""Session temp roots of this install.

  session-tmp.py run -- AGENT [ARG...]   run an agent with its own TMPDIR, removed when it exits
  session-tmp.py sweep [--max-age-hours N]   remove leftover roots no process holds open

The session-bin shims start every Sortie agent process through `run`. Its root lives under
.watchdog/tmp/ of this install; a detached reaper removes it when the agent process exits,
including SIGKILL of its process group. `sweep` (watchdog) removes what a killed reaper left.
Nothing outside .watchdog/tmp/ and the shared Go cache under .watchdog/go/ is ever removed.
"""
import argparse
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time

DIR = Path(__file__).resolve().parent
SHIM_DIR = DIR / 'session-bin'
# Tools an agent finds first on its PATH: macOS mktemp would ignore TMPDIR.
AGENT_BIN = DIR / 'agent-bin'
GO_LIMIT = 2 << 30


def tmp_base():
    return DIR / '.watchdog' / 'tmp'


def go_root():
    return DIR / '.watchdog' / 'go'


def remove(path):
    """Remove a tree whose clones and Go module copies may be read-only; never follow links."""
    def writable(function, name, _error):
        os.chmod(os.path.dirname(name), stat.S_IRWXU)
        if os.path.isdir(name) and not os.path.islink(name):
            os.chmod(name, stat.S_IRWXU)
        function(name)
    if sys.version_info >= (3, 12):
        shutil.rmtree(path, onexc=writable)
    else:
        shutil.rmtree(path, onerror=writable)


def holders(path):
    """Processes with a cwd or an open file under path; None when it cannot be told."""
    path = os.path.realpath(path)
    inside = lambda target: target == path or target.startswith(path + os.sep)
    proc = Path('/proc')
    if (proc / 'self' / 'fd').is_dir():
        found = set()
        for entry in proc.iterdir():
            if not entry.name.isdigit():
                continue
            links = [entry / 'cwd']
            try:
                links += list((entry / 'fd').iterdir())
            except OSError:
                pass
            for link in links:
                try:
                    if inside(os.readlink(link)):
                        found.add(int(entry.name))
                except OSError:
                    pass
        return found
    try:
        result = subprocess.run(['lsof', '-t', '+D', path], capture_output=True, text=True, timeout=300)
    except (OSError, subprocess.SubprocessError):
        return None
    pids = {int(line) for line in result.stdout.split() if line.isdigit()}
    if result.returncode not in (0, 1) or (result.returncode == 0 and not pids):
        return None
    return pids


def size(path):
    total = 0
    for parent, _dirs, files in os.walk(path):
        for name in files:
            try:
                total += os.lstat(os.path.join(parent, name)).st_size
            except OSError:
                pass
    return total


def sweep(max_age_hours):
    base, now = tmp_base(), time.time()
    entries = sorted(base.iterdir()) if base.is_dir() else []
    for entry in entries:
        # Only real directories the run command made; a link is never followed or removed.
        if entry.is_symlink() or not entry.is_dir():
            continue
        if now - entry.lstat().st_mtime < max_age_hours * 3600:
            continue
        held = holders(entry)
        if held is None:
            print(f'session-tmp: kept {entry.name}, cannot tell whether a process holds it')
        elif held:
            print(f'session-tmp: kept {entry.name}, held open by pid {" ".join(map(str, sorted(held)))}')
        else:
            try:
                remove(entry)
                print(f'session-tmp: removed {entry.name}')
            except OSError as error:
                print(f'session-tmp: could not remove {entry.name}: {error.strerror}')
    # The shared Go caches are bounded: over the limit and unused, they start over.
    cache = go_root()
    if cache.is_dir() and not cache.is_symlink() and size(cache) > GO_LIMIT and holders(cache) == set():
        remove(cache)
        print('session-tmp: removed the shared Go cache over its limit')
    return 0


def session_label():
    # Sortie runs every agent in its workspace, named after the issue identifier.
    label = re.sub(r'[^A-Za-z0-9_.-]', '', Path.cwd().name)[:32]
    return label or 'session'


def start_reaper(root):
    """A detached process that removes root once this process has gone, however it went."""
    read_end, write_end = os.pipe()
    first = os.fork()
    if first == 0:
        try:
            os.close(write_end)
            os.setsid()
            os.chdir('/')
            if os.fork():
                os._exit(0)
            null = os.open(os.devnull, os.O_RDWR)
            for fd in (0, 1, 2):
                os.dup2(null, fd)
            for name in ('SIGHUP', 'SIGINT', 'SIGTERM'):
                signal.signal(getattr(signal, name), signal.SIG_IGN)
            while os.read(read_end, 1):
                pass
            remove(root)
        finally:
            os._exit(0)
    os.close(read_end)
    os.waitpid(first, 0)
    # Not inheritable: only this process holds the write end, so its exit is the reaper's EOF.
    return write_end


def run(command):
    if not command:
        print('usage: session-tmp.py run -- AGENT [ARG...]', file=sys.stderr)
        return 2
    env = dict(os.environ)
    env['PATH'] = os.pathsep.join(part for part in env.get('PATH', '').split(os.pathsep)
                                  if part and os.path.realpath(part) != os.path.realpath(SHIM_DIR))
    program = shutil.which(command[0], path=env['PATH'])
    if not program:
        print(f'session-tmp: {command[0]} not found on PATH', file=sys.stderr)
        return 127
    tmp_base().mkdir(parents=True, exist_ok=True)
    root = tempfile.mkdtemp(prefix=session_label() + '-', dir=tmp_base())
    start_reaper(root)
    # Claude Code gives its shell commands a TMPDIR under CLAUDE_CODE_TMPDIR; both stay in root.
    env.update(PATH=str(AGENT_BIN) + os.pathsep + env['PATH'], TMPDIR=root + '/', TMP=root, TEMP=root, CLAUDE_CODE_TMPDIR=root,
               GOCACHE=str(go_root() / 'build'), GOMODCACHE=str(go_root() / 'mod'),
               GOFLAGS=' '.join(filter(None, [env.get('GOFLAGS', ''), '-modcacherw'])))
    child = subprocess.Popen([program] + command[1:], env=env)

    def forward(number, _frame):
        child.send_signal(number)
    for name in ('SIGHUP', 'SIGINT', 'SIGTERM'):
        signal.signal(getattr(signal, name), forward)
    code = child.wait()
    if code < 0:
        signal.signal(-code, signal.SIG_DFL)
        os.kill(os.getpid(), -code)
    return code


def main():
    if sys.argv[1:2] == ['run']:
        command = sys.argv[2:]
        return run(command[1:] if command[:1] == ['--'] else command)
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('action', choices=('sweep',))
    parser.add_argument('--max-age-hours', type=float, default=24)
    return sweep(parser.parse_args().max_age_hours)


if __name__ == '__main__':
    sys.exit(main())
