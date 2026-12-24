#!/usr/bin/env python3
"""Open milestone resolution for installed issue producers; diagnostics go to stderr."""
import argparse
import json
from pathlib import Path
import subprocess
import sys


def read(repo, path, missing_ok=False):
    result = subprocess.run(['gh', 'api', f'repos/{repo}/{path}'],
                            capture_output=True, text=True, timeout=60)
    if result.returncode:
        if missing_ok:
            try:
                if json.loads(result.stdout).get('status') == '404':
                    return None
            except ValueError:
                pass
        raise RuntimeError('milestone lookup failed; no issue created')
    return json.loads(result.stdout)


def resolve(repo, source=None, process=None):
    if source is not None:
        milestone = source.get('milestone')
        origin = f'source #{source["number"]}'
    else:
        if process is None:
            receipt = Path(__file__).with_name('render-inputs.json')
            process = json.loads(receipt.read_text()).get('process_milestone') if receipt.exists() else None
        if not process:
            # Older install receipts can use the target repository's existing process setting.
            import base64
            config = read(repo, 'contents/scripts/gates.json', missing_ok=True)
            process = (json.loads(base64.b64decode(config['content'])).get('factoryLoop', {}).get('currentMilestone')
                       if config else None)
        milestone = read(repo, f'milestones/{process}', missing_ok=True) if process else None
        origin = 'configured process milestone'
    if milestone and milestone.get('state') == 'open':
        return milestone
    reason = 'is closed' if milestone else 'is missing'
    print(f'milestone: {origin} {reason}; creating without a milestone; controller assignment required',
          file=sys.stderr, flush=True)
    return None


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', required=True)
    args = parser.parse_args()
    try:
        milestone = resolve(args.repo, json.load(sys.stdin))
        if milestone:
            print(milestone['title'])
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.TimeoutExpired):
        parser.exit(1, 'milestone lookup failed; no issue created\n')
