#!/usr/bin/env python3
"""Replace this process with COMMAND as its own responsible process: own-process.py COMMAND [ARG...]

macOS checks privacy permissions (TCC) against the responsible process, which a child inherits
from the app whose shell started it. start-sortie.sh runs Sortie through this file, so a permission
granted to bin/sortie applies to its sessions whichever app the start came from. The pid stays the
same. Elsewhere, or when macOS refuses, COMMAND still starts, as a plain exec.
"""
import os
import signal
import sys

POSIX_SPAWN_SETEXEC = 0x0040  # <spawn.h>: replace the caller, as exec does, instead of forking.


def disclaimed_exec(command):
    """Return only on failure, with the reason."""
    try:
        import ctypes  # Not at the top: a Python that cannot load it must still start COMMAND.
    except ImportError as error:
        return f'ctypes does not load: {error}'
    libc = ctypes.CDLL(None)
    try:
        # Not in a public header; browsers and debuggers use it for the same purpose.
        disclaim = libc.responsibility_spawnattrs_setdisclaim
    except AttributeError:
        return 'this macOS has no responsibility_spawnattrs_setdisclaim'
    attributes = ctypes.c_void_p()  # posix_spawnattr_t is a pointer on macOS.
    reference = ctypes.byref(attributes)
    code = (libc.posix_spawnattr_init(reference) or
            libc.posix_spawnattr_setflags(reference, ctypes.c_short(POSIX_SPAWN_SETEXEC)) or
            disclaim(reference, 1))
    if not code:
        argv = [os.fsencode(argument) for argument in command]
        environment = [key + b'=' + value for key, value in os.environb.items()]
        code = libc.posix_spawn(None, argv[0], None, reference,
                                (ctypes.c_char_p * (len(argv) + 1))(*argv, None),
                                (ctypes.c_char_p * (len(environment) + 1))(*environment, None))
    return os.strerror(code)


def main(command):
    if not command:
        print('usage: own-process.py COMMAND [ARG...]', file=sys.stderr)
        return 2
    # Python ignores these two, and an ignored signal survives exec.
    for number in (signal.SIGPIPE, signal.SIGXFSZ):
        signal.signal(number, signal.SIG_DFL)
    if sys.platform == 'darwin':
        print('own-process: not its own responsible process: ' + disclaimed_exec(command),
              file=sys.stderr, flush=True)
    os.execv(command[0], command)


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
