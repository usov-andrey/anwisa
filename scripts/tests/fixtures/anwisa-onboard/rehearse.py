"""Execute all README shell blocks verbatim in a scratch checkout on the CI host."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


# The only simulated boundary: no credentials or GitHub writes in a public CI job.
GH = '''#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
with open(os.environ['ONBOARD_CALLS'], 'a') as calls:
    calls.write(json.dumps(args) + '\\n')
if args[:1] == ['api']:
    if args[-1].endswith('/permission'):
        role = os.environ.get('ONBOARD_PERMISSION', 'write')
        if role == 'unavailable': sys.exit(1)
        print(json.dumps({'permission': role}))
    elif args[-1].endswith('/invitations?per_page=100'):
        mode = os.environ.get('ONBOARD_INVITATION', 'none')
        if mode == 'unavailable': sys.exit(1)
        print(json.dumps([[{'invitee': {'login': 'example-reviewer'}, 'permissions': mode}]]))
    elif args[1].endswith('/labels?per_page=100'):
        print(os.environ.get('ONBOARD_LABELS', ''))
    else: sys.exit(1)
elif args[:2] == ['label', 'create']:
    pass
else: sys.exit(1)
'''


def run(args, **kwargs):
    subprocess.run(list(map(str, args)), check=True, timeout=900, **kwargs)


def github_fixture(directory):
    tools = directory / 'tools'
    tools.mkdir()
    gh = tools / 'gh'
    gh.write_text(GH)
    gh.chmod(0o755)
    return {**os.environ, 'PATH': str(tools) + os.pathsep + os.environ['PATH'],
            'ONBOARD_CALLS': str(directory / 'github-calls.jsonl')}


def target_fixture(directory):
    target = directory / 'target'
    run(['git', 'init', '-b', 'main', target])
    (target / 'AGENTS.md').write_text('# Scratch target\nRun the target checks before publishing.\n')
    run(['git', '-C', target, 'add', '.'])
    run(['git', '-C', target, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
         'commit', '-m', 'Scratch target'])
    return target


def shell_blocks(root):
    blocks = re.findall(r'^```sh\n(.*?)^```$', (root / 'README.md').read_text(), re.M | re.S)
    if not blocks:
        raise RuntimeError('README has no executable shell blocks')
    return blocks


def rehearse(root):
    with tempfile.TemporaryDirectory(prefix='anwisa-readme-') as temporary:
        scratch = Path(temporary).resolve()
        checkout = scratch / 'anwisa'
        run(['git', 'clone', '--no-hardlinks', root, checkout])
        # Preserve tracked candidate edits for regression probes; a clean CI checkout
        # contributes an empty patch, so its receipt still records the exact CI HEAD.
        patch = subprocess.check_output(['git', '-C', str(root), 'diff', '--binary', 'HEAD'])
        if patch:
            run(['git', '-C', checkout, 'apply', '-'], input=patch)
        target = target_fixture(scratch)
        env = github_fixture(scratch)
        # Standard git URL rewriting keeps the README command identical, including its
        # public target URL, while making the repository fully disposable and local.
        config = scratch / 'gitconfig'
        env['GIT_CONFIG_GLOBAL'] = str(config)
        env['GIT_CONFIG_NOSYSTEM'] = '1'
        run(['git', 'config', '--file', config, f'url.{target.as_uri()}.insteadOf',
             'https://github.com/example-org/example-app.git'])
        installed = scratch / 'install'
        onboarded = False
        for index, block in enumerate(shell_blocks(checkout)):
            print(f'README command block {index + 1}:\n{block}', flush=True)
            run(['/bin/bash', '-euo', 'pipefail', '-c', block], cwd=checkout, env=env)
            if 'scripts/anwisa/onboard.ps1' in block:
                onboarded = True
            if not onboarded and installed.exists():
                raise RuntimeError('README command created the final install path before onboarding')
            if index == 0:
                # The README asks the reader to set both paths. The other fields it names keep
                # the example's values, which the GitHub fixture and the URL rewrite expect.
                inputs = checkout / 'build/install.json'
                data = json.loads(inputs.read_text())
                data['directory'] = str(installed)
                data['repository_inputs'] = str(checkout / 'examples/consumer/repository-inputs')
                inputs.write_text(json.dumps(data))
        for relative in ('repo/AGENTS.md', 'anwisa/.git/HEAD', 'bin/sortie', 'render-inputs.json'):
            if not (installed / relative).is_file():
                raise RuntimeError(f'README did not install {relative}')
        run([installed / 'bin/sortie', 'validate', '--format', 'json', installed / 'WORKFLOW.md'],
            env={**env, 'SORTIE_GH_TOKEN': 'validation-only'})
        run(['python3', '-B', installed / 'install-drift.py', '--validate-setup'], env=env)
        calls = [json.loads(line) for line in (scratch / 'github-calls.jsonl').read_text().splitlines()]
        if not any('/collaborators/example-reviewer/permission' in ' '.join(call) for call in calls):
            raise RuntimeError('README installation skipped the reviewer access check')
        print('README scratch install: all commands, pinned patched build and installed validate passed', flush=True)


if __name__ == '__main__':
    rehearse(Path(sys.argv[1]).resolve())
