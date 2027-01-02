#!/usr/bin/env python3
"""Change one dispatch role in this install and render it in place.

Usage: set-role.py <role> <agent> [<model>] [<effort>]
"""
import argparse
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from receipt_change import change_receipt, run_command


def set_role(directory, role, agent, model=None, effort=None):
    selection = {'agent': agent}
    if model is not None:
        selection['model'] = model
    if effort is not None:
        selection['effort'] = effort

    def edit(inputs):
        rules = inputs.get('agents', {}).get('rules') if isinstance(inputs.get('agents'), dict) else None
        if not isinstance(rules, dict) or role not in rules:
            raise ValueError(f'unknown role {role!r}; known roles: {", ".join(sorted(rules)) if isinstance(rules, dict) else "none"}')
        rules[role] = selection

    _, inputs, updated, backup = change_receipt(directory, 'role', role, edit)
    res_model = selection.get('model', (inputs['agents'].get('models') or {}).get(agent, ''))
    res_effort = selection.get('effort', inputs['agents'].get('effort', ''))
    if not updated:
        return f'set-role: {role} already {agent} ({res_model}, {res_effort}); no files changed'
    return f'set-role: {role} -> {agent} ({res_model}, {res_effort}); updated {updated} file(s); backup {backup}'


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('role')
    parser.add_argument('agent')
    parser.add_argument('model', nargs='?')
    parser.add_argument('effort', nargs='?')
    args = parser.parse_args(argv)
    run_command('set-role', parser, lambda: set_role(
        Path(__file__).resolve().parent, args.role, args.agent, args.model, args.effort))


if __name__ == '__main__':
    main()
