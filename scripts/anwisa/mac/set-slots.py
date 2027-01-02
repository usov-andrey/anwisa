#!/usr/bin/env python3
"""Change how many sessions this install runs at once and render it in place.

Usage: set-slots.py <N>
"""
import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from receipt_change import change_receipt, run_command

# runs-report.py reads it: a past pause is measured against the slots of its own time.
HISTORY = '.watchdog/slots-history.jsonl'


def set_slots(directory, slots):
    if slots < 1:
        raise ValueError('slots must be positive (0 is unlimited)')
    note = []

    def record(before, _):
        try:
            with (directory / HISTORY).open('a', encoding='utf-8') as history:
                history.write(json.dumps({'at': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
                                          'from': before['slots'], 'to': slots}) + '\n')
        except OSError as error:
            note.append(f'; not recorded in {HISTORY} ({type(error).__name__}), so runs-report.py measures older pauses by {slots}')

    before, _, updated, backup = change_receipt(
        directory, 'slots', str(slots), lambda inputs: inputs.update(slots=slots), after=record)
    if not updated:
        return f'set-slots: already {slots}; no files changed'
    return f'set-slots: {before["slots"]} -> {slots}; updated {updated} file(s); backup {backup}' + ''.join(note)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('slots', type=int, metavar='N')
    args = parser.parse_args(argv)
    run_command('set-slots', parser, lambda: set_slots(Path(__file__).resolve().parent, args.slots))


if __name__ == '__main__':
    main()
