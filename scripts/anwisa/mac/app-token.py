#!/usr/bin/env python3
"""Installation tokens of the implementer GitHub App; prints no token to a terminal or log.

Used only when the install has app.json (rendered from --app-file). Without it, start-sortie.sh
keeps the owner's plain `gh auth token`, as installs for outside users do.

  app-token.py check CONFIG             onboarding: mint once, keep nothing; one status line
  app-token.py refresh                  watchdog: mint when under 30 minutes are left; one status line
  app-token.py exec [--sortie] -- CMD   supply an App token unless a caller provides its own
  app-token.py git-credential get       git credential helper protocol on a pipe

The App's private key stays at app.json's key_path in the owner's secret store, outside every
repository. The cached token lives in .app-token/token.json (0600), which Sortie's mac11 patch
rereads through SORTIE_GH_TOKEN_FILE, so a token minted here reaches Sortie without a restart.
"""
import base64
import fcntl
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone

DIR = Path(__file__).resolve().parent
CONFIG = DIR / 'app.json'
CACHE_DIR = DIR / '.app-token'
CACHE = CACHE_DIR / 'token.json'
SHIM_DIR = DIR / 'app-bin'
# Requested on every mint, so a token never reaches more than the install's repository and these.
PERMISSIONS = {'contents': 'write', 'pull_requests': 'write', 'issues': 'write', 'workflows': 'write',
               'checks': 'read', 'metadata': 'read', 'actions': 'write', 'statuses': 'read'}
WATCHDOG_MINUTES = 30
USE_MINUTES = 5
# A non-credential occupies GH_TOKEN so a gh lookup that bypasses the shim cannot
# use the host's stored login. Only the shim replaces it with a usable token.
APP_REQUIRED = 'anwisa-app-shim-required'


class MintError(Exception):
    pass


def load_config(path=CONFIG):
    try:
        config = json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError) as error:
        raise MintError(f'no readable {path.name} in {path.parent} ({type(error).__name__})')
    for key in ('slug', 'app_id', 'installation_id', 'bot_user_id', 'repository', 'key_path'):
        if not str(config.get(key) or '').strip():
            raise MintError(f'{path.name} has no {key}')
    return config


def api_url():
    # Tests point this at a local fake; a real install never sets it.
    url = os.environ.get('ANWISA_APP_API_URL', 'https://api.github.com').rstrip('/')
    if not (url.startswith('https://') or url.startswith('http://127.0.0.1:')):
        raise MintError('ANWISA_APP_API_URL must be https or a 127.0.0.1 test server')
    return url


def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b'=').decode('ascii')


def app_jwt(config, now):
    # GitHub allows at most 10 minutes; iat is backdated a minute for clock drift.
    header = b64url(json.dumps({'alg': 'RS256', 'typ': 'JWT'}, separators=(',', ':')).encode())
    claims = b64url(json.dumps({'iat': now - 60, 'exp': now + 480, 'iss': str(config['app_id'])},
                               separators=(',', ':')).encode())
    signing_input = f'{header}.{claims}'.encode('ascii')
    key = Path(config['key_path'])
    if not os.access(key, os.R_OK):
        raise MintError(f'private key not readable at {key}')
    # Only the key path is an argument; the signing input and signature travel through pipes.
    try:
        signed = subprocess.run(['openssl', 'dgst', '-sha256', '-sign', str(key)], input=signing_input,
                                capture_output=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise MintError(f'openssl failed to run ({type(error).__name__})')
    if signed.returncode != 0 or not signed.stdout:
        raise MintError(f'openssl could not sign with {key} (exit {signed.returncode})')
    return signing_input.decode('ascii') + '.' + b64url(signed.stdout)


def mint(config, permissions=None):
    permissions = PERMISSIONS if permissions is None else permissions
    owner, _, name = config['repository'].partition('/')
    request = urllib.request.Request(
        f"{api_url()}/app/installations/{config['installation_id']}/access_tokens", method='POST',
        data=json.dumps({'repositories': [name], 'permissions': permissions}).encode(),
        headers={'Authorization': 'Bearer ' + app_jwt(config, int(time.time())),
                 'Accept': 'application/vnd.github+json', 'X-GitHub-Api-Version': '2022-11-28',
                 'User-Agent': 'anwisa-app-token'})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            body = json.load(response)
    except urllib.error.HTTPError as error:
        try:
            detail = str(json.load(error).get('message', ''))[:160]
        except (ValueError, AttributeError):
            detail = ''
        raise MintError(f'GitHub answered {error.code} to the token request {detail}'.rstrip())
    except (urllib.error.URLError, OSError, ValueError) as error:
        raise MintError(f'token request failed ({type(error).__name__})')
    token, expires = body.get('token'), body.get('expires_at')
    if not isinstance(token, str) or not token or not isinstance(expires, str):
        raise MintError('token response had no token or expires_at')
    granted = [repo.get('full_name') for repo in body.get('repositories') or []]
    if granted != [config['repository']] or body.get('permissions') != permissions:
        raise MintError('token response is broader or narrower than ' + config['repository'] +
                        ' with the requested permissions; check the App installation')
    try:
        expires_at = int(datetime.fromisoformat(expires.replace('Z', '+00:00')).timestamp())
    except (ValueError, OverflowError):
        raise MintError('token response had an invalid expires_at')
    if not 0 < expires_at - time.time() <= 3600:
        raise MintError('token response lifetime must be positive and at most one hour')
    return {'token': token, 'expires_at': expires_at, 'repository': owner + '/' + name}


def read_cache():
    try:
        cached = json.loads(CACHE.read_text(encoding='utf-8'))
        token = cached.get('token')
        if isinstance(token, str) and token and isinstance(cached.get('expires_at'), int):
            return cached
    except (OSError, ValueError, AttributeError):
        pass
    return None


def write_cache(entry):
    CACHE_DIR.mkdir(mode=0o700, exist_ok=True)
    os.chmod(CACHE_DIR, 0o700)
    temporary = CACHE_DIR / 'token.json.tmp'
    descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(descriptor, 'w', encoding='utf-8') as handle:
        json.dump(entry, handle)
    # Atomic for readers: Sortie and the shims see the old or the new file, never half of one.
    os.replace(temporary, CACHE)


def fresh_token(minutes):
    """Return a cached token with at least `minutes` left, minting one under a lock if needed."""
    config = load_config()
    CACHE_DIR.mkdir(mode=0o700, exist_ok=True)
    with open(CACHE_DIR / 'lock', 'w') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        cached = read_cache()
        if (cached and cached.get('repository') == config['repository'] and
                cached['expires_at'] - time.time() >= minutes * 60):
            return cached, config, False
        entry = mint(config)
        write_cache(entry)
        return entry, config, True


def refresh():
    try:
        entry, config, minted = fresh_token(WATCHDOG_MINUTES)
    except MintError as error:
        print(f'app token: mint failed: {error}')
        return 1
    left = int((entry['expires_at'] - time.time()) // 60)
    print(f"app token: {config['slug']}[bot] {'minted' if minted else 'cached'}, {left} min left")
    return 0


def check(path, permissions=None):
    """Prove that the App reaches the repository with these permissions; the token is dropped."""
    try:
        config = load_config(Path(path))
        mint(config, permissions)
    except MintError as error:
        print(f'app token: mint failed: {error}')
        return 1
    print(f"app token: {config['slug']}[bot] can reach {config['repository']}")
    return 0


def without_shims(path):
    return os.pathsep.join(part for part in path.split(os.pathsep)
                           if part and Path(part).resolve() != SHIM_DIR.resolve())


def exec_command(args):
    sortie = args[:1] == ['--sortie']
    if sortie:
        args = args[1:]
    if args[:1] == ['--']:
        args = args[1:]
    if not args:
        print('usage: app-token.py exec [--sortie] -- COMMAND [ARG...]', file=sys.stderr)
        return 2
    env = dict(os.environ)
    env['PATH'] = without_shims(env.get('PATH', ''))
    # Review sessions supply their own identity. They must not depend on the App's mint.
    if sortie or not env.get('GH_TOKEN') or env['GH_TOKEN'] == APP_REQUIRED:
        try:
            entry, config, _ = fresh_token(USE_MINUTES)
        except MintError as error:
            print(f'app token: mint failed: {error}', file=sys.stderr)
            return 1
        if not sortie:
            env['GH_TOKEN'] = entry['token']
    if sortie:
        # Agents inherit only the App identity, even when the launcher has a personal token.
        env.pop('GITHUB_TOKEN', None)
        # Sortie keeps tracker.api_key from start; the mac11 patch rereads the cache file instead.
        bot = config['slug'] + '[bot]'
        email = f"{config['bot_user_id']}+{bot}@users.noreply.github.com"
        env.update(GH_TOKEN=APP_REQUIRED, SORTIE_GH_TOKEN=entry['token'], SORTIE_GH_TOKEN_FILE=str(CACHE),
                   PATH=str(SHIM_DIR) + os.pathsep + env['PATH'], GIT_TERMINAL_PROMPT='0',
                   GIT_AUTHOR_NAME=bot, GIT_AUTHOR_EMAIL=email,
                   GIT_COMMITTER_NAME=bot, GIT_COMMITTER_EMAIL=email)
        # An empty helper clears the owner's keychain and gh helpers; then only this one answers.
        helper = f"!'{sys.executable}' -B '{Path(__file__).resolve()}' git-credential"
        pairs = [('credential.helper', ''), ('credential.helper', helper)]
        count = int(env.get('GIT_CONFIG_COUNT', '0') or 0)
        for index, (key, value) in enumerate(pairs, start=count):
            env[f'GIT_CONFIG_KEY_{index}'] = key
            env[f'GIT_CONFIG_VALUE_{index}'] = value
        env['GIT_CONFIG_COUNT'] = str(count + len(pairs))
    program = shutil.which(args[0], path=env['PATH'])
    if not program:
        print(f'app token: {args[0]} not found on PATH', file=sys.stderr)
        return 127
    os.execve(program, [program] + args[1:], env)


def git_credential(args):
    if args[:1] != ['get']:
        return 0
    attributes = dict(line.split('=', 1) for line in sys.stdin.read().splitlines() if '=' in line)
    if attributes.get('protocol') != 'https' or attributes.get('host') != 'github.com':
        return 0
    if sys.stdout.isatty():
        print('app token: refusing to write a token to a terminal', file=sys.stderr)
        return 1
    try:
        entry, _, _ = fresh_token(USE_MINUTES)
    except MintError as error:
        print(f'app token: mint failed: {error}', file=sys.stderr)
        return 1
    sys.stdout.write(f"username=x-access-token\npassword={entry['token']}\n")
    return 0


def main(argv):
    command, args = (argv[0], argv[1:]) if argv else ('', [])
    if command == 'check' and len(args) == 1:
        return check(args[0])
    if command == 'refresh':
        return refresh()
    if command == 'exec':
        return exec_command(args)
    if command == 'git-credential':
        return git_credential(args)
    print(__doc__.split('\n\n')[2], file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
