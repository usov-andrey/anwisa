#!/usr/bin/env python3
"""Reviewer environment for pwsh-startup.py; no credential is returned on stdout.

reviewer-app.json is a non-secret render input. One scoped token is minted for each
invocation; its receipt is fsynced before the child receives it. Repository
profiles select which repositories require the App. Only app-token.py signs and mints.
Run as a command with a config file, it mints once for onboarding, keeps nothing and reports
whether the App reaches the repository.
"""
import importlib.util
import json
import os
from pathlib import Path
import runpy
import sys
from datetime import datetime, timezone

PERMISSIONS = {'contents': 'read', 'pull_requests': 'write', 'checks': 'write', 'metadata': 'read'}
DIR = Path(__file__).resolve().parent
REPOSITORY_INPUTS = runpy.run_path(str(DIR / 'repository_inputs.py'))
RepositoryInputError = REPOSITORY_INPUTS['RepositoryInputError']


def input_directory():
    return REPOSITORY_INPUTS['input_directory'](install=DIR)


def token_helper():
    spec = importlib.util.spec_from_file_location('app_token', DIR / 'app-token.py')
    helper = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(helper)
    return helper


def environment(repo, directory=None):
    profile = REPOSITORY_INPUTS['repository_profile'](directory or input_directory(), repo)
    config_path = Path(os.environ.get('ANWISA_REVIEWER_APP_CONFIG', DIR / 'reviewer-app.json'))
    if not config_path.is_file():
        if profile.get('appRequired'):
            raise ValueError('reviewer App is required; configure reviewer-app.json (docs/process/reviewer-app-form.md)')
        return None
    config = json.loads(config_path.read_text(encoding='utf-8'))
    if config['repository'].lower() != repo.lower():
        if profile.get('appRequired'):
            raise ValueError('reviewer App configuration targets a different repository')
        return None
    helper = token_helper()
    token = helper.mint(config, PERMISSIONS)
    receipt = {'issued_at': datetime.now(timezone.utc).isoformat(),
               'expires_at': token['expires_at'], 'repository': config['repository'],
               'app_id': config['app_id'], 'permissions': PERMISSIONS,
               'agent': os.environ.get('ANWISA_AGENT', 'sortie-reviewer'),
               'run_id': os.environ.get('SORTIE_RUN_ID', str(os.getpid()))}
    log = config_path.parent / '.reviewer-token' / 'issuance.jsonl'
    log.parent.mkdir(mode=0o700, exist_ok=True)
    fd = os.open(log, os.O_APPEND | os.O_CREAT | os.O_WRONLY, 0o600)
    with os.fdopen(fd, 'a', encoding='utf-8') as handle:
        handle.write(json.dumps(receipt) + '\n')
        handle.flush()
        os.fsync(handle.fileno())
    env = dict(os.environ)
    env.pop('GITHUB_TOKEN', None)
    env['GH_TOKEN'] = token['token']
    env.update(ANWISA_REVIEWER_APP_ID=str(config['app_id']),
               ANWISA_REVIEWER_APP_LOGIN=config['slug'] + '[bot]',
               ANWISA_REVIEWER_APP_REPO=config['repository'],
               ANWISA_REVIEWER_APP_EXPIRES=str(token['expires_at']))
    # The implementer shim respects GH_TOKEN, but remove it to avoid depending on its mint.
    env['PATH'] = helper.without_shims(env.get('PATH', ''))
    return env


if __name__ == '__main__':
    raise SystemExit(token_helper().check(sys.argv[1], PERMISSIONS))
