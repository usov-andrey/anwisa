#!/usr/bin/env python3
"""Change one dispatch role in this install and render it in place.

Usage: set-role.py <role> <agent> [<model>] [<effort>]
"""
import argparse
import contextlib
from datetime import date
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time

LOCK_WAIT_SECONDS = 8.0


@contextlib.contextmanager
def install_lock(directory, wait_seconds=LOCK_WAIT_SECONDS):
    lock_path = directory / '.watchdog/install-update/lock'
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    with lock_path.open('a', encoding='utf-8') as lock:
        deadline = time.monotonic() + wait_seconds
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise ValueError(
                        'install update or another role change holds .watchdog/install-update/lock; nothing changed'
                    ) from None
                time.sleep(0.05)
        try:
            yield
        finally:
            fcntl.flock(lock, fcntl.LOCK_UN)


def load_drift(directory):
    spec = importlib.util.spec_from_file_location('install_drift', directory / 'install-drift.py')
    loaded = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(loaded)
    return loaded


def validate_workflow(directory, workflow):
    env = {**os.environ, 'SORTIE_GH_TOKEN': 'validation-only'}
    try:
        proc = subprocess.run([str(directory / 'bin/sortie'), 'validate', '--format', 'json', str(workflow)],
                              capture_output=True, text=True, env=env, timeout=60)
    except (OSError, subprocess.SubprocessError) as error:
        raise ValueError(f'bin/sortie validate failed: {type(error).__name__}') from None
    try:
        report = json.loads(proc.stdout)
    except ValueError:
        report = None
    if proc.returncode == 0 and isinstance(report, dict) and report.get('valid') is True:
        return
    if isinstance(report, dict) and report.get('errors'):
        detail = '; '.join(e.get('message') or e.get('check') or '' for e in report['errors'] if isinstance(e, dict))
        if detail:
            raise ValueError('WORKFLOW.md validation failed: ' + detail)
    raise ValueError(f'WORKFLOW.md validation failed (exit {proc.returncode})')


def backup_dir(directory, role):
    stem = 'backup-role-' + date.today().isoformat() + '-' + (re.sub(r'[^A-Za-z0-9_-]+', '-', role).strip('-') or 'role')
    path, number = directory / stem, 1
    while path.exists():
        number += 1
        path = directory / f'{stem}-{number}'
    return path


def place(source, target):
    target.parent.mkdir(parents=True, exist_ok=True)
    temporary = target.with_name(f'.{target.name}.set-role.{os.getpid()}')
    try:
        shutil.copy(source, temporary)
        os.replace(temporary, target)
    except OSError:
        temporary.unlink(missing_ok=True)
        raise


def set_role(directory, role, agent, model=None, effort=None):
    with install_lock(directory):
        drift = load_drift(directory)
        inputs = json.loads((directory / 'render-inputs.json').read_text(encoding='utf-8'))
        template = drift.validate_pin(directory, inputs)
        diff = drift.compare(directory, inputs, template)
        if diff != 'no differences':
            raise ValueError('install differs from its template: ' + diff)
        rules = inputs.get('agents', {}).get('rules') if isinstance(inputs.get('agents'), dict) else None
        if not isinstance(rules, dict) or role not in rules:
            raise ValueError(f'unknown role {role!r}; known roles: {", ".join(sorted(rules)) if isinstance(rules, dict) else "none"}')

        next_inputs = json.loads(json.dumps(inputs))
        selection = {'agent': agent}
        if model is not None:
            selection['model'] = model
        if effort is not None:
            selection['effort'] = effort
        next_inputs['agents']['rules'][role] = selection

        with tempfile.TemporaryDirectory(prefix='anwisa-set-role-') as scratch:
            fresh = drift.render_receipt(template, next_inputs, Path(scratch))
            validate_workflow(directory, fresh / 'WORKFLOW.md')
            files = sorted(p.relative_to(fresh) for p in fresh.rglob('*') if p.is_file())
            replaced = [r for r in files if (directory / r).is_file() and (
                (directory / r).read_bytes() != (fresh / r).read_bytes() or
                (directory / r).stat().st_mode & 0o777 != (fresh / r).stat().st_mode & 0o777)]
            new = [r for r in files if not (directory / r).exists()]
            updates = sorted(replaced + new, key=lambda r: (r == Path('WORKFLOW.md'), r.as_posix()))
            res_model = selection.get('model', (next_inputs['agents'].get('models') or {}).get(agent, ''))
            res_effort = selection.get('effort', next_inputs['agents'].get('effort', ''))
            if not updates:
                return f'set-role: {role} already {agent} ({res_model}, {res_effort}); no files changed'
            backup = backup_dir(directory, role)
            backup.mkdir()
            try:
                for relative in replaced:
                    (backup / relative).parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(directory / relative, backup / relative)
            except OSError:
                shutil.rmtree(backup, ignore_errors=True)
                raise
            placed, replaced_set = [], set(replaced)
            try:
                for relative in updates:
                    place(fresh / relative, directory / relative)
                    placed.append(relative)
            except OSError:
                for relative in reversed(placed):
                    try:
                        place(backup / relative, directory / relative) if relative in replaced_set else (directory / relative).unlink(missing_ok=True)
                    except OSError:
                        pass
                raise
            return f'set-role: {role} -> {agent} ({res_model}, {res_effort}); updated {len(updates)} file(s); backup {backup.name}'


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('role')
    parser.add_argument('agent')
    parser.add_argument('model', nargs='?')
    parser.add_argument('effort', nargs='?')
    args = parser.parse_args(argv)
    if os.environ.get('SORTIE_ISSUE_ID') or os.environ.get('SORTIE_WORKSPACE'):
        parser.exit(3, 'set-role: refused inside a Sortie agent session\n')
    try:
        print(set_role(Path(__file__).resolve().parent, args.role, args.agent, args.model, args.effort))
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        parser.exit(1, f'set-role: {error}\n')


if __name__ == '__main__':
    main()
