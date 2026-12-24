#!/usr/bin/env python3
"""Offline install/template comparison. Print names and versions, never file contents."""
import argparse
import importlib.util
import inspect
import json
from pathlib import Path
import re
import subprocess
import tempfile

TEMPLATE_PATHS = ('scripts/anwisa/mac', 'scripts/sortie/mac')


def template_path(clone):
    # Prefer the new implementation when an old entry-point wrapper remains.
    for relative in TEMPLATE_PATHS:
        if (clone / relative / 'render.py').is_file():
            return clone / relative
    raise ValueError('pinned template missing')


def build_version(readme):
    builds = re.findall(r'^## (?:Sortie|Anwisa) build: (\S+)$', readme, re.M)
    if len(builds) != 1:
        raise ValueError('missing or ambiguous build heading')
    return builds[0]


# Owner-specific receipt keys (README "Render inputs") and what an install loses without them.
# check.sh says what is off; the first two have no default, so the install no longer renders.
OWNER_INPUTS = {'trusted_authors': 'required; add the owner and reviewer logins',
                'reviewer_login': 'required; add the reviewer account login',
                'time_zone': "runs report times use the Mac's own zone",
                'process_cost_repo': 'process-cost receipts are not read',
                'form_checks': 'a PR red only on its form still gets a review session'}


def git(clone, *args):
    return subprocess.run(['git', '-C', str(clone), *args], capture_output=True,
                          text=True, timeout=10)


def validate_pin(directory, inputs):
    clone = directory / 'anwisa'
    pin = inputs['anwisa_pin']
    if not re.fullmatch(r'[0-9a-f]{40}', pin):
        raise ValueError('invalid pin')
    head = git(clone, 'rev-parse', 'HEAD')
    if head.returncode or head.stdout.strip() != pin:
        raise ValueError('anwisa HEAD differs from pin or clone missing')
    if git(clone, 'symbolic-ref', '-q', 'HEAD').returncode != 1:
        raise ValueError('anwisa must be detached at pin')
    if git(clone, 'diff', '--quiet', 'HEAD', '--').returncode:
        raise ValueError('anwisa has tracked changes')
    # Shared scripts keep gitignored runtime records (blind reads, owned PIDs) here.
    extra = git(clone, 'ls-files', '--others', '--exclude-standard')
    if extra.returncode or extra.stdout:
        raise ValueError('anwisa has untracked files')
    return template_path(clone)


def render_receipt(template, inputs, scratch):
    """Render the template with an install's own receipt into scratch/render."""
    spec = importlib.util.spec_from_file_location('pinned_render', template / 'render.py')
    renderer = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(renderer)
    parameters = inspect.signature(renderer.render).parameters
    fresh = scratch / 'render'
    if 'repository_inputs' not in parameters:
        inputs = {key: value for key, value in inputs.items() if key != 'repository_inputs'}
    if 'additional_directories' in parameters:
        receipt = scratch / 'inputs.json'
        receipt.write_text(json.dumps(inputs), encoding='utf-8')
        renderer.render_inputs(receipt, fresh)
        return fresh

    # Old pins keep their original receipt interface for rollback.
    settings = scratch / 'agents.json'
    settings.write_text(json.dumps(inputs['agents']), encoding='utf-8')
    args = {key: value for key, value in inputs.items()
            if key not in ('agents', 'game_tools', 'app', 'reviewer_app', 'additional_directories')}
    args.setdefault('games', False)
    for key in ('anwisa_repo', 'profile_dirs'):
        if key not in parameters:
            args.pop(key, None)
    if inputs.get('game_tools') is not None:
        tools = scratch / 'game-tools.json'
        tools.write_text(json.dumps(inputs['game_tools']), encoding='utf-8')
        args['game_tools_file'] = tools
    for key, argument in (('app', 'app_file'), ('reviewer_app', 'reviewer_app_file')):
        if inputs.get(key) is not None:
            app = scratch / (key + '.json')
            app.write_text(json.dumps({k: v for k, v in inputs[key].items() if k != 'repository'}),
                           encoding='utf-8')
            args[argument] = app
    renderer.render(fresh, **args, agents_file=settings)
    return fresh


def compare(directory, inputs, template):
    expected = build_version((template / 'README.md').read_text(encoding='utf-8'))
    try:
        build = subprocess.run([str(directory / 'bin/sortie'), '--version'], capture_output=True,
                               text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        build = subprocess.CompletedProcess([], 1, stdout='')
    # Do not relay arbitrary binary output, even on failure.
    version = re.search(r'(?<![\w.-])\d+\.\d+\.\d+(?:-[A-Za-z0-9.-]+)?(?![\w.-])', build.stdout)
    actual = version[0] if version and build.returncode == 0 else 'unknown'
    differences = [] if actual == expected else [f'bin/sortie={actual} (template={expected})']
    with tempfile.TemporaryDirectory(prefix='sortie-drift-') as scratch:
        fresh = render_receipt(template, inputs, Path(scratch))
        # Compare only template-managed files: local data/secrets are never opened or listed.
        for expected_file in sorted(fresh.rglob('*')):
            if not expected_file.is_file():
                continue
            relative = expected_file.relative_to(fresh)
            installed = directory / relative
            if (any((directory / part).is_symlink() for part in (relative, *relative.parents)) or
                    not installed.is_file() or
                    installed.read_bytes() != expected_file.read_bytes() or
                    installed.stat().st_mode & 0o111 != expected_file.stat().st_mode & 0o111):
                differences.append(relative.as_posix())
    return '; '.join(differences) if differences else 'no differences'


def owner_inputs_warning(inputs):
    """One line naming the owner inputs this receipt lacks, or None when it has them all."""
    # A reviewer App supplies the reviewer login (render.py), so the receipt needs no explicit one.
    missing = [key for key in OWNER_INPUTS if not inputs.get(key) and
               not (key == 'reviewer_login' and inputs.get('reviewer_app'))]
    if not missing:
        return None
    if len(missing) == 1:
        return f'warning: render input {missing[0]} missing: {OWNER_INPUTS[missing[0]]}'
    return 'warning: render inputs missing: ' + '; '.join(f'{key} ({OWNER_INPUTS[key]})' for key in missing)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--validate-pin', action='store_true')
    parser.add_argument('--validate-setup', action='store_true')
    parser.add_argument('--owner-inputs', action='store_true',
                        help='warn about missing owner-specific render inputs; silent otherwise')
    args = parser.parse_args()
    directory = Path(__file__).resolve().parent
    if args.owner_inputs:
        # An unreadable receipt is already reported by the drift line; add nothing here.
        try:
            warning = owner_inputs_warning(json.loads(
                (directory / 'render-inputs.json').read_text(encoding='utf-8')))
        except (OSError, ValueError, AttributeError):
            warning = None
        if warning:
            print(warning)
        return
    try:
        inputs = json.loads((directory / 'render-inputs.json').read_text(encoding='utf-8'))
        template = validate_pin(directory, inputs)
        if args.validate_pin:
            return
        result = compare(directory, inputs, template)
        if args.validate_setup:
            if result != 'no differences':
                raise ValueError('install differs from pinned render')
            return
    except (OSError, ValueError, KeyError, TypeError, IndexError,
            subprocess.SubprocessError, AttributeError):
        # Exception text may contain data from inputs or subprocesses. Keep diagnostics fixed.
        result = 'unknown (check render-inputs.json, anwisa pin/clean detached clone, bin/sortie)'
        if args.validate_pin or args.validate_setup:
            print('anwisa setup: invalid; controller must restore the pinned clean detached clone and render')
            raise SystemExit(75)
    # Release-1 updaters already accept this line when installing a newer pin.
    print('installation - template: ' + result)


if __name__ == '__main__':
    main()
