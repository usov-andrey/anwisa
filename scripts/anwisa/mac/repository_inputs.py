"""Load operator-owned repository policy for a render or an installed command."""
import hashlib
import json
import os
from pathlib import Path
import re

ENV = 'ANWISA_REPOSITORY_INPUTS'
REPOSITORIES = 'reviewer-repositories.json'


class RepositoryInputError(ValueError):
    pass


def read_object(path):
    try:
        data = json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError):
        raise RepositoryInputError(f'Cannot read JSON input {path}') from None
    if not isinstance(data, dict):
        raise RepositoryInputError(f'Expected a JSON object in {path}')
    return data


def input_directory(value=None, *, install=None):
    if value is None and install is not None:
        receipt = install / 'render-inputs.json'
        if receipt.is_file():
            value = read_object(receipt).get('repository_inputs')
    if value is None:
        value = os.environ.get(ENV)
    if not isinstance(value, str) or not value or not Path(value).is_absolute():
        raise RepositoryInputError(f'Set repository_inputs or {ENV} to an absolute repository input directory')
    return Path(value).resolve()


def repository_profile(directory, repo):
    path = directory / REPOSITORIES
    profiles = read_object(path)
    for digest, row in profiles.items():
        if (not re.fullmatch(r'[0-9a-f]{64}', digest) or not isinstance(row, dict) or
                any(key in row and type(row[key]) is not bool for key in ('appRequired', 'pairedCutover', 'policy', 'ciHistory')) or
                ('ci' in row and row['ci'] not in ('manifest', 'protection')) or
                ('requiresGate' in row and row['requiresGate'] != 'arch-content-pure') or
                ('canon' in row and (not isinstance(row['canon'], str) or
                                     not re.fullmatch(r'[a-zA-Z0-9_-]+', row['canon'])))):
            raise RepositoryInputError(f'Invalid repository profile in {path}')
    return profiles.get(hashlib.sha256(repo.lower().encode()).hexdigest(), {})


def render_profile(directory, repo):
    profile = repository_profile(directory, repo)
    if 'canon' in profile:
        read_object(directory / f'repo-protection-canon.{profile["canon"]}.json')
    return profile
