#!/usr/bin/env python3
"""Run a command synchronously with total and log inactivity limits."""
import argparse
import math
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

POLL_SECONDS = 0.1
TERM_GRACE_SECONDS = 2
TOTAL_EXIT = 124
QUIET_EXIT = 125


def positive_seconds(value):
    seconds = float(value)
    if not math.isfinite(seconds) or seconds <= 0:
        raise argparse.ArgumentTypeError('expected a finite positive number of seconds')
    return seconds


def stop_group(process):
    # Keep the leader unreaped through both signals so its group ID cannot be reused.
    try:
        os.killpg(process.pid, signal.SIGTERM)
        time.sleep(TERM_GRACE_SECONDS)
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    except PermissionError:
        # macOS can report EPERM for a group with only an unreaped zombie.
        if sys.platform != 'darwin' or process.poll() is None:
            raise
    process.wait()


def run(args, command):
    interrupted = None

    def remember_signal(signum, _frame):
        nonlocal interrupted
        interrupted = signum

    for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, remember_signal)

    with args.stdout.open('wb') as stdout, args.stderr.open('wb') as stderr, args.pgid_file.open('w') as pgid_file:
        started = time.monotonic()
        process = subprocess.Popen(command, stdout=stdout, stderr=stderr, start_new_session=True)
        try:
            pgid_file.write(f'{process.pid}\n')
            pgid_file.flush()
            total_deadline = started + args.total_seconds
            quiet_deadline = started + args.quiet_seconds
            stdout_size = stderr_size = 0
            while interrupted is None:
                status = process.poll()
                if status is not None:
                    return status if status >= 0 else 128 - status

                now = time.monotonic()
                next_stdout = os.fstat(stdout.fileno()).st_size
                next_stderr = os.fstat(stderr.fileno()).st_size
                if next_stdout > stdout_size or next_stderr > stderr_size:
                    quiet_deadline = now + args.quiet_seconds
                stdout_size, stderr_size = next_stdout, next_stderr

                deadline = min(total_deadline, quiet_deadline)
                if now >= deadline:
                    break
                time.sleep(min(POLL_SECONDS, deadline - now))
            else:
                return 128 + interrupted
        finally:
            if process.returncode is None:
                stop_group(process)
        if deadline == total_deadline:
            print('bounded-run: total limit reached', file=sys.stderr)
            return TOTAL_EXIT
        print('bounded-run: quiet limit reached', file=sys.stderr)
        return QUIET_EXIT


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--stdout', type=Path, required=True)
    parser.add_argument('--stderr', type=Path, required=True)
    parser.add_argument('--pgid-file', type=Path, required=True)
    parser.add_argument('--total-seconds', type=positive_seconds, required=True)
    parser.add_argument('--quiet-seconds', type=positive_seconds, required=True)
    parser.add_argument('command', nargs=argparse.REMAINDER, metavar='-- COMMAND [ARG ...]')
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ['--'] else args.command
    if not command:
        parser.error('a command is required')
    if len({path.resolve() for path in (args.stdout, args.stderr, args.pgid_file)}) != 3:
        parser.error('--stdout, --stderr and --pgid-file must be separate files')
    try:
        return run(args, command)
    except OSError as error:
        print(f'bounded-run: {error}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
