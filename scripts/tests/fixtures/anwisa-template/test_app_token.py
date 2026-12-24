"""Implementer GitHub App tokens: real rendered entry points against a local fake GitHub.

Only GitHub (a 127.0.0.1 server), the real gh and the Sortie binary are substituted. The App key
is an RSA key generated per test; the helper signs with the real openssl.
"""
import base64
import http.server
import importlib.util
import json
import os
from pathlib import Path
import pty
import re
import secrets
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
from datetime import datetime, timedelta, timezone

ROOT = Path(sys.argv.pop(1)) / 'scripts/anwisa/mac'
PERMISSIONS = {'contents': 'write', 'pull_requests': 'write', 'issues': 'write', 'workflows': 'write',
               'checks': 'read', 'metadata': 'read', 'actions': 'write', 'statuses': 'read'}
APP = {'slug': 'anwisa-implementer', 'app_id': 4242, 'installation_id': 77, 'bot_user_id': 9001}
BOT = 'anwisa-implementer[bot]'
EMAIL = '9001+anwisa-implementer[bot]@users.noreply.github.com'


class FakeGitHub(http.server.ThreadingHTTPServer):
    def __init__(self):
        super().__init__(('127.0.0.1', 0), Handler)
        self.requests, self.tokens, self.mode = [], [], 'ok'
        self.authenticated = []
        self.expired = set()
        self.granted_permissions = PERMISSIONS
        self.url = f'http://127.0.0.1:{self.server_address[1]}'


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        server = self.server
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        server.requests.append(dict(path=self.path, body=body, authorization=self.headers['Authorization']))
        if server.mode == 'unauthorized':
            return self.answer(401, {'message': 'A JSON web token could not be decoded'})
        token = 'ghs_' + secrets.token_hex(18)
        server.tokens.append(token)
        repositories = [{'full_name': 'owner/' + name} for name in body['repositories']]
        if server.mode == 'broad':
            repositories.append({'full_name': 'owner/other'})
        expires = (datetime.now(timezone.utc) + timedelta(hours=1)).strftime('%Y-%m-%dT%H:%M:%SZ')
        self.answer(201, {'token': token, 'expires_at': expires, 'permissions': server.granted_permissions,
                          'repository_selection': 'selected', 'repositories': repositories})

    def do_GET(self):
        token = self.headers.get('Authorization')
        if token == 'Bearer plain-fixture':
            login = 'fixture-user'
        elif any(token == 'Bearer ' + candidate for candidate in self.server.tokens
                 if candidate not in self.server.expired):
            login = BOT
        else:
            return self.answer(401, {'message': 'Bad credentials'})
        self.server.authenticated.append(login)
        self.answer(200, {'login': login})

    def answer(self, status, payload):
        data = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def executable(path, text):
    path.write_text(text)
    path.chmod(0o755)
    return path


class AppToken(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name).resolve()
        self.server = FakeGitHub()
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        # openssl is wrapped only to record its argv; signing is the real openssl.
        self.tools = self.base / 'tools'
        self.tools.mkdir()
        self.argv_log = self.base / 'argv.log'
        real_openssl = shutil.which('openssl')
        executable(self.tools / 'openssl', f'#!/bin/sh\nprintf "openssl %s\\n" "$*" >> "{self.argv_log}"\n'
                                           f'exec "{real_openssl}" "$@"\n')
        # The real gh is replaced by a recorder of its argv and the GH_TOKEN it receives.
        self.gh_log = self.base / 'gh.jsonl'
        executable(self.tools / 'gh', f'''#!{sys.executable}
import json, os, sys
import urllib.error, urllib.request
with open({str(self.gh_log)!r}, 'a') as log:
    log.write(json.dumps({{'argv': sys.argv, 'token': os.environ.get('GH_TOKEN')}}) + '\\n')
if os.environ.get('FIXTURE_CHECK_AUTH'):
    request = urllib.request.Request(os.environ['ANWISA_APP_API_URL'] + '/auth',
                                     headers={{'Authorization': 'Bearer ' + os.environ.get('GH_TOKEN', '')}})
    try:
        with urllib.request.urlopen(request, timeout=5) as response:
            login = json.load(response)['login']
    except urllib.error.HTTPError as error:
        sys.exit(f'HTTP {{error.code}}: Bad credentials')
    if sys.argv[1:3] == ['issue', 'view']:
        print('OPEN\\nanwisa:stage-review')
    elif sys.argv[1:3] == ['api', 'user']:
        print(login)
else:
    print('comment posted')
''')
        self.key = self.base / 'secrets/app.pem'
        self.key.parent.mkdir(mode=0o700)
        subprocess.run(['openssl', 'genrsa', '-out', str(self.key), '2048'], check=True, capture_output=True)
        self.public = self.base / 'app.pub'
        subprocess.run(['openssl', 'rsa', '-in', str(self.key), '-pubout', '-out', str(self.public)],
                       check=True, capture_output=True)
        self.env = dict(os.environ, ANWISA_APP_API_URL=self.server.url,
                        PATH=str(self.tools) + os.pathsep + os.environ['PATH'])
        for key in ('SORTIE_ISSUE_ID', 'SORTIE_WORKSPACE', 'SORTIE_GH_TOKEN_FILE', 'GH_TOKEN', 'GITHUB_TOKEN',
                    'GIT_CONFIG_COUNT', 'BASH_ENV'):
            self.env.pop(key, None)

    def install(self, app=True, name='rehearsal'):
        output = self.base / name
        args = [sys.executable, '-B', str(ROOT / 'render.py'), '--repo', 'owner/' + name,
                '--dir', str(output), '--name', name, '--slots', '1',
                '--output', str(output), '--trusted-author', 'owner-login', '--trusted-author', 'reviewer-login', '--reviewer-login', 'reviewer-login']
        if app:
            app_file = self.base / 'app-input.json'
            app_file.write_text(json.dumps(dict(APP, key_path=str(self.key))))
            args += ['--app-file', str(app_file)]
        result = subprocess.run(args, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return output

    def run_helper(self, output, *args, **kwargs):
        return subprocess.run([sys.executable, '-B', str(output / 'app-token.py'), *args], env=kwargs.pop('env', self.env),
                              capture_output=True, text=True, timeout=60, **kwargs)

    def expire_cache(self, output):
        cache = output / '.app-token/token.json'
        entry = json.loads(cache.read_text())
        self.server.expired.add(entry['token'])
        cache.write_text(json.dumps(dict(entry, expires_at=0)))
        return cache

    def assert_no_token(self, *texts):
        for token in self.server.tokens:
            for text in texts:
                self.assertNotIn(token, text)
            if self.argv_log.exists():
                self.assertNotIn(token, self.argv_log.read_text())
        for request in self.server.requests:
            jwt = request['authorization'].split()[-1]
            for text in texts:
                self.assertNotIn(jwt, text)
            if self.argv_log.exists():
                self.assertNotIn(jwt, self.argv_log.read_text())

    def test_refresh_mints_a_scoped_token_and_never_prints_it(self):
        output = self.install()
        first = self.run_helper(output, 'refresh')
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        self.assertRegex(first.stdout, r'^app token: anwisa-implementer\[bot\] minted, (59|60) min left\n$')
        request = self.server.requests[0]
        self.assertEqual(request['path'], '/app/installations/77/access_tokens')
        self.assertEqual(request['body'], {'repositories': ['rehearsal'], 'permissions': PERMISSIONS})
        # The JWT is RS256 over header.claims with the App's key, at most ten minutes long.
        header, claims, signature = request['authorization'].removeprefix('Bearer ').split('.')
        decoded = json.loads(base64.urlsafe_b64decode(claims + '=' * (-len(claims) % 4)))
        self.assertEqual(decoded['iss'], '4242')
        self.assertLessEqual(decoded['exp'] - decoded['iat'], 600)
        (self.base / 'sig').write_bytes(base64.urlsafe_b64decode(signature + '=' * (-len(signature) % 4)))
        verify = subprocess.run(['openssl', 'dgst', '-sha256', '-verify', str(self.public), '-signature',
                                 str(self.base / 'sig')], input=f'{header}.{claims}'.encode(), capture_output=True)
        self.assertEqual(verify.returncode, 0, verify.stderr)
        cache = output / '.app-token/token.json'
        self.assertEqual(stat.S_IMODE(cache.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(cache.parent.stat().st_mode), 0o700)
        self.assertEqual(json.loads(cache.read_text())['token'], self.server.tokens[0])
        second = self.run_helper(output, 'refresh')
        self.assertIn('cached', second.stdout)
        self.assertEqual(len(self.server.requests), 1)
        self.assertIn('openssl dgst -sha256 -sign ' + str(self.key), self.argv_log.read_text())
        self.assert_no_token(first.stdout, first.stderr, second.stdout, second.stderr)

    def test_gh_shim_gives_the_token_only_through_the_environment_and_remints_after_expiry(self):
        output = self.install()
        shim_env = dict(self.env, PATH=str(output / 'app-bin') + os.pathsep + self.env['PATH'])
        first = subprocess.run([str(output / 'app-bin/gh'), 'issue', 'comment', '1', '--body', 'done'],
                               env=shim_env, capture_output=True, text=True, timeout=60)
        self.assertEqual(first.returncode, 0, first.stderr)
        # A session longer than an hour: the first token has expired, the next call mints anew.
        self.expire_cache(output)
        second = subprocess.run([str(output / 'app-bin/gh'), 'pr', 'create', '--fill'],
                                env=shim_env, capture_output=True, text=True, timeout=60)
        self.assertEqual(second.returncode, 0, second.stderr)
        calls = [json.loads(line) for line in self.gh_log.read_text().splitlines()]
        self.assertEqual([call['argv'][1:] for call in calls],
                         [['issue', 'comment', '1', '--body', 'done'], ['pr', 'create', '--fill']])
        self.assertEqual([call['token'] for call in calls], self.server.tokens)
        self.assertEqual(len(set(self.server.tokens)), 2)
        self.assertEqual(calls[0]['argv'][0], str(self.tools / 'gh'))
        for call in calls:
            self.assertFalse(any(token in arg for arg in call['argv'] for token in self.server.tokens))
        self.assertEqual((first.stdout, second.stdout), ('comment posted\n', 'comment posted\n'))
        self.assert_no_token(first.stdout, first.stderr, second.stdout, second.stderr)

    def test_gh_shim_preserves_the_callers_token_without_requiring_an_app_mint(self):
        output = self.install()
        refreshed = self.run_helper(output, 'refresh')
        self.assertEqual(refreshed.returncode, 0, refreshed.stderr)
        caller_token = 'reviewer-fixture-value'
        shim_env = dict(self.env, PATH=str(output / 'app-bin') + os.pathsep + self.env['PATH'])
        shim_env['GH_TOKEN'] = caller_token
        for expired in (False, True):
            with self.subTest(expired=expired):
                if expired:
                    self.expire_cache(output)
                    self.server.mode = 'unauthorized'
                result = subprocess.run([str(output / 'app-bin/gh'), 'api', 'user'],
                                        env=shim_env, capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 0, result.stderr)
                call = json.loads(self.gh_log.read_text().splitlines()[-1])
                self.assertEqual(call['token'], caller_token)
                self.assertEqual(call['argv'], [str(self.tools / 'gh'), 'api', 'user'])
                self.assertNotIn(caller_token, result.stdout + result.stderr)
                self.assert_no_token(result.stdout, result.stderr)
        self.assertEqual(len(self.server.requests), 1)

    def test_reaction_uses_current_app_token_and_plain_install_keeps_its_token(self):
        app = self.install()
        plain = self.install(app=False, name='plain')
        refreshed = self.run_helper(app, 'refresh')
        self.assertEqual(refreshed.returncode, 0, refreshed.stderr)
        startup_token = self.server.tokens[0]
        cache = self.expire_cache(app)
        reaction_input = self.base / 'reaction.json'
        reaction_input.write_text('{"subject":{}}')
        for install in (app, plain):
            with self.subTest(install=install.name):
                result_file = self.base / (install.name + '-result.json')
                hook = install / 'hooks/reaction-triage.sh'
                env = dict(self.env, FIXTURE_CHECK_AUTH='1', SORTIE_ISSUE_IDENTIFIER='42',
                           SORTIE_REACTION_KIND='ci_failure', SORTIE_REACTION_INPUT=str(reaction_input),
                           SORTIE_REACTION_RESULT=str(result_file))
                env['SORTIE_GH_TOKEN_FILE'] = str(cache)
                if install == app:
                    env['SORTIE_GH_TOKEN'] = startup_token
                    command = ['/bin/sh', str(hook)]
                else:
                    # The plain hook fixes PATH; inject the fake gh as a shell function.
                    env['SORTIE_GH_TOKEN'] = 'plain-fixture'
                    env['FIXTURE_GH'] = str(self.tools / 'gh')
                    command = ['bash', '-c', 'gh() { "$FIXTURE_GH" "$@"; }; export -f gh; exec bash "$1"',
                               'fixture', str(hook)]
                result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=30)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(json.loads(result_file.read_text()), {'disposition': 'handled'})
                self.assertIn('handed back to the implementer', result.stdout)
                self.assert_no_token(result.stdout, result.stderr)
        self.assertEqual(len(self.server.tokens), 2)
        self.assertEqual(self.server.authenticated, [BOT, BOT, 'fixture-user', 'fixture-user'])

    def test_codex_gh_uses_app_under_login_profile_and_fails_if_mint_fails(self):
        app = self.install()
        plain = self.install(app=False, name='plain')
        personal = self.base / 'personal'
        personal.mkdir()
        personal_login = self.base / 'personal-login'
        executable(personal / 'gh', '''#!/bin/sh
if [ -n "${GH_TOKEN:-}" ]; then exit 1; fi
touch "$FIXTURE_PERSONAL_LOGIN"
echo fixture-personal
''')
        profile = self.base / 'bash-profile'
        profile.write_text('if shopt -q login_shell; then export PATH="$FIXTURE_PERSONAL:$PATH"; fi\n')
        # Stand in for Codex's shell tool, including the snapshot of the login environment.
        executable(self.tools / 'codex', f'''#!{sys.executable}
import os, subprocess, sys
args = sys.argv[1:]
env = dict(os.environ)
if args[-1] != 'app-server':
    sys.exit('expected app-server')
if '--disable' not in args or args[args.index('--disable') + 1] != 'shell_snapshot':
    env['PATH'] = subprocess.check_output(['/bin/bash', '-lc', 'printf "%s" "$PATH"'], text=True)
shell_flag = '-c' if 'allow_login_shell=false' in args else '-lc'
os.execve('/bin/bash', ['bash', shell_flag, env['FIXTURE_COMMAND']], env)
''')
        env = dict(self.env, BASH_ENV=str(profile), FIXTURE_PERSONAL=str(personal),
                   FIXTURE_PERSONAL_LOGIN=str(personal_login), FIXTURE_CHECK_AUTH='1',
                   FIXTURE_COMMAND='gh api user')
        # Confirm the profile really shadows gh and uses the saved login in a plain session.
        control = subprocess.run([str(plain / 'session-bin/codex'), 'app-server'],
                                 env=dict(env, SORTIE_GH_TOKEN_FILE=str(app / '.app-token/token.json')),
                                 capture_output=True, text=True, timeout=30)
        self.assertEqual((control.returncode, control.stdout), (0, 'fixture-personal\n'), control.stderr)
        self.assertTrue(personal_login.exists())
        personal_login.unlink()
        # Start with the same App environment and rendered agent entry point that Sortie uses.
        session = ('exec', '--sortie', '--', str(app / 'session-bin/codex'), 'app-server')
        healthy = self.run_helper(app, *session, env=env)
        self.assertEqual((healthy.returncode, healthy.stdout), (0, BOT + '\n'), healthy.stderr)
        bypassed = self.run_helper(app, *session, env=dict(env, FIXTURE_COMMAND='PATH="$FIXTURE_PERSONAL:$PATH" gh api user'))
        self.assertNotEqual(bypassed.returncode, 0)
        # Remove the cache after the session starts, so the agent's gh must mint again.
        self.server.mode = 'unauthorized'
        refused = self.run_helper(app, *session, env=dict(
            env, FIXTURE_COMMAND='rm "$SORTIE_GH_TOKEN_FILE" && gh api user'))
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn('app token: mint failed', refused.stderr)
        self.assertFalse(personal_login.exists())
        self.assertEqual(self.server.authenticated, [BOT])
        self.assert_no_token(healthy.stdout, healthy.stderr, bypassed.stdout, bypassed.stderr,
                             refused.stdout, refused.stderr)

    def test_sortie_environment_pushes_and_commits_as_the_bot(self):
        output = self.install()
        home = self.base / 'home'
        home.mkdir()
        # The owner's own helper must not answer for github.com inside Sortie's environment.
        (home / '.gitconfig').write_text('[credential]\n\thelper = "!f() { echo username=owner-login; echo password=owner-pat; }; f"\n')
        env = dict(self.env, HOME=str(home), XDG_CONFIG_HOME=str(home / '.config'))
        env.update({'GH_TOKEN': 'inherited-owner-gh-fixture', 'GITHUB_TOKEN': 'inherited-owner-github-fixture'})
        dump = self.base / 'env.json'
        recorder = executable(self.base / 'record-env', f'#!{sys.executable}\nimport json, os\n'
                              f'open({str(dump)!r}, "w").write(json.dumps(dict(os.environ)))\n')
        started = self.run_helper(output, 'exec', '--sortie', '--', str(recorder), env=env)
        self.assertEqual(started.returncode, 0, started.stderr)
        sortie_env = json.loads(dump.read_text())
        token = self.server.tokens[0]
        self.assertEqual(sortie_env['SORTIE_GH_TOKEN'], token)
        self.assertEqual(sortie_env['SORTIE_GH_TOKEN_FILE'], str(output / '.app-token/token.json'))
        self.assertTrue(sortie_env['PATH'].startswith(str(output / 'app-bin') + os.pathsep))
        self.assertNotEqual(sortie_env.get('GH_TOKEN'), 'inherited-owner-gh-fixture')
        self.assertFalse('GITHUB_TOKEN' in sortie_env, 'Sortie inherited GITHUB_TOKEN')
        # The agent's inherited shim must use the App, rather than either launch token.
        comment = subprocess.run(['gh', 'issue', 'comment', '1', '--body', 'done'],
                                 env=sortie_env, capture_output=True, text=True, timeout=60)
        self.assertEqual(comment.returncode, 0, comment.stderr)
        self.assertEqual(json.loads(self.gh_log.read_text())['token'], token)
        fill = subprocess.run(['git', 'credential', 'fill'], input='protocol=https\nhost=github.com\n\n',
                              env=sortie_env, capture_output=True, text=True, timeout=60)
        self.assertEqual(fill.returncode, 0, fill.stderr)
        self.assertIn('username=x-access-token\n', fill.stdout)
        self.assertIn('password=' + token + '\n', fill.stdout)
        self.assertNotIn('owner-pat', fill.stdout)
        repo = self.base / 'work'
        subprocess.run(['git', 'init', '-q', str(repo)], check=True, env=sortie_env)
        subprocess.run(['git', '-C', str(repo), 'commit', '-q', '--allow-empty', '-m', 'scratch'],
                       check=True, env=sortie_env)
        identity = subprocess.run(['git', '-C', str(repo), 'log', '-1', '--format=%an <%ae>|%cn <%ce>'],
                                  check=True, env=sortie_env, capture_output=True, text=True).stdout.strip()
        self.assertEqual(identity, f'{BOT} <{EMAIL}>|{BOT} <{EMAIL}>')
        # The credential helper writes a token only to a pipe, never to a terminal.
        primary, secondary = pty.openpty()
        try:
            refused = subprocess.run([sys.executable, '-B', str(output / 'app-token.py'), 'git-credential', 'get'],
                                     input=b'protocol=https\nhost=github.com\n', stdout=secondary,
                                     stderr=subprocess.PIPE, env=self.env, timeout=60)
            os.close(secondary)
            secondary = None
            echoed = b''
            while True:
                try:
                    chunk = os.read(primary, 4096)
                except OSError:
                    break
                if not chunk:
                    break
                echoed += chunk
        finally:
            os.close(primary)
            if secondary is not None:
                os.close(secondary)
        self.assertEqual(refused.returncode, 1)
        self.assertNotIn(token.encode(), echoed)
        self.assert_no_token(started.stdout, started.stderr, comment.stdout, comment.stderr,
                             fill.stderr, refused.stderr.decode())

    def assert_startup_checks(self, checks, expected):
        self.assertTrue(checks.keys() == expected, 'startup record must contain only named checks')
        for name in sorted(expected):
            self.assertTrue(checks[name] is True, name)

    def test_start_sortie_passes_the_app_token_in_the_environment_only(self):
        sentinel = 'unrelated-startup-fixture-value'
        token_file_check = 'SORTIE_GH_TOKEN_FILE must match App mode'
        for name in ('app', 'plain', 'plain-with-token-file', 'plain-without-ctypes'):
            app = name == 'app'
            without_ctypes = name == 'plain-without-ctypes'
            planted_failure = name == 'plain-with-token-file'
            with self.subTest(mode=name):
                output = self.install(app=app, name=name)
                executable(output / 'pgrep', '#!/bin/sh\nexit 1\n')
                executable(output / 'gh', '#!/bin/sh\n[ "$*" = "auth token" ] && echo plain-owner-token\n')
                record = output / 'sortie-run.json'
                token_cache = output / '.app-token/token.json'
                (output / 'bin').mkdir()
                # Compare values in the child so the record and unittest failures contain only check results.
                # The rendered helper runs unchanged after this line, which shows any host that it ran.
                helper = output / 'own-process.py'
                helper.write_text("import os; os.environ['FIXTURE_OWN_PROCESS'] = str(os.getpid())\n" +
                                  helper.read_text())
                if without_ctypes:
                    # Python looks here first for the helper's imports, and not for the stand-in's in bin/.
                    (output / 'ctypes.py').write_text("raise ImportError('made-up missing library')\n")
                executable(output / 'bin/sortie', f'''#!{sys.executable}
import json, os, sys, time
from pathlib import Path

app = {app!r}
cache = Path({str(token_cache)!r})
own_process = True
if sys.platform == 'darwin':
    # What macOS checks privacy permissions against; other systems have no such process.
    import ctypes
    own_process = ctypes.CDLL(None).responsibility_get_pid_responsible_for_pid(os.getpid()) == os.getpid()
token = json.loads(cache.read_text())['token'] if app else 'plain-owner-token'
checks = {{
    'startup arguments must match': sys.argv[1:] == {['--log-format', 'json', '--log-level', 'info',
                                                     str(output / 'WORKFLOW.md')]!r},
    'SORTIE_GH_TOKEN must match the launch token': os.environ.get('SORTIE_GH_TOKEN') == token,
    {token_file_check!r}: (os.environ.get('SORTIE_GH_TOKEN_FILE') == str(cache) if app
                           else 'SORTIE_GH_TOKEN_FILE' not in os.environ),
    'own-process.py must become Sortie': os.environ.get('FIXTURE_OWN_PROCESS') == str(os.getpid()),
    'Sortie must be its own responsible process': own_process,
}}
if app:
    checks['GIT_AUTHOR_NAME must match the App bot'] = os.environ.get('GIT_AUTHOR_NAME') == {BOT!r}
    checks['App token must be absent from argv'] = all(token not in arg for arg in sys.argv)
else:
    checks['plain PATH must omit the App shim prefix'] = not os.environ['PATH'].startswith(
        {str(output / 'app-bin')!r})
Path({str(record)!r}).write_text(json.dumps(checks))
print('sortie started', flush=True)
time.sleep(6)
''')
                # Use fixture tools, the test interpreter and system utilities only.
                env = {
                    'HOME': str(self.base),
                    'TMPDIR': str(self.base),
                    'PATH': os.pathsep.join((str(output), str(self.tools), str(Path(sys.executable).parent),
                                             os.defpath)),
                    'ANWISA_APP_API_URL': self.server.url,
                }
                if planted_failure:
                    # Send made-up values through the real launcher to exercise the unsafe failure case.
                    env.update(SORTIE_GH_TOKEN_FILE=str(self.base / 'unused-token.json'),
                               STARTUP_FIXTURE_SENTINEL=sentinel)
                started = subprocess.run(['bash', str(output / 'start-sortie.sh'), 'start'], env=env,
                                         capture_output=True, text=True, timeout=60)
                log_file = output / 'sortie.log'
                log = log_file.read_text() if log_file.exists() else ''
                # Only file names, line numbers and exception types: the log may hold environment values.
                cause = re.findall(r'[\w.-]+", line \d+|^\w+(?:Error|Exception)\b', log, re.MULTILINE)
                self.assertEqual(started.returncode, 0, f'start-sortie.sh must succeed; sortie.log: {cause}')
                self.assertTrue('started (pid' in started.stdout, 'launcher must report the started process')
                raw_record = record.read_text()
                self.assertTrue('sortie started' in log, 'fake Sortie must report startup')
                self.assertFalse(any(sentinel in text for text in (raw_record, started.stdout, started.stderr, log)),
                                 'unrelated environment value reached a startup record or output')
                expected = {'startup arguments must match', 'SORTIE_GH_TOKEN must match the launch token',
                            token_file_check, 'own-process.py must become Sortie',
                            'Sortie must be its own responsible process'}
                if app:
                    self.assertTrue(json.loads(token_cache.read_text())['token'] == self.server.tokens[-1],
                                    'App cache must contain the minted token')
                    expected.update(('GIT_AUTHOR_NAME must match the App bot', 'App token must be absent from argv'))
                    output_texts = (raw_record, started.stdout, started.stderr, log, self.argv_log.read_text())
                    credentials = self.server.tokens + [request['authorization'].split()[-1]
                                                        for request in self.server.requests]
                    self.assertFalse(any(value in text for value in credentials for text in output_texts),
                                     'App credential reached a startup record or output')
                else:
                    expected.add('plain PATH must omit the App shim prefix')
                    self.assertFalse((output / 'app.json').exists())
                checks = json.loads(raw_record)
                if without_ctypes and sys.platform == 'darwin':
                    self.assertTrue('own-process: not its own responsible process: ctypes' in log,
                                    'sortie.log must say why Sortie is not its own responsible process')
                    checks['Sortie must be its own responsible process'] = True
                if planted_failure:
                    with self.assertRaisesRegex(AssertionError, token_file_check + '$') as failure:
                        self.assert_startup_checks(checks, expected)
                    self.assertFalse(sentinel in str(failure.exception), 'failure must omit the environment value')
                    # All other expectations must still pass in the failure probe.
                    self.assert_startup_checks(dict(checks, **{token_file_check: True}), expected)
                else:
                    self.assert_startup_checks(checks, expected)

    def test_watchdog_reports_a_failed_mint(self):
        output = self.install()
        self.server.mode = 'unauthorized'
        # Only the watchdog's neighbours are stubbed; the watchdog and the helper are the rendered ones.
        executable(output / 'check.sh', '#!/bin/sh\necho "rehearsal: pid=1 last_tick=1 min errors_total=0"\n')
        executable(output / 'install-update.py', '#!/usr/bin/env python3\n')
        (output / '.watchdog').mkdir()
        tick = subprocess.run(['bash', str(output / 'watchdog.sh')], env=self.env,
                              capture_output=True, text=True, timeout=120)
        self.assertEqual(tick.returncode, 0, tick.stderr)
        line = 'rehearsal: app token: mint failed: GitHub answered 401 to the token request A JSON web token could not be decoded'
        self.assertIn(line, (output / '.watchdog/restarts.log').read_text())
        self.assertIn('app token: mint failed: GitHub answered 401', (output / '.watchdog/status.md').read_text())
        # A key that is gone fails before any request, with its path and no content.
        self.key.unlink()
        missing = self.run_helper(output, 'refresh')
        self.assertEqual((missing.returncode, missing.stdout),
                         (1, f'app token: mint failed: private key not readable at {self.key}\n'))
        self.server.mode = 'ok'
        healthy = self.install(name='healthy')
        executable(healthy / 'check.sh', '#!/bin/sh\necho "healthy: pid=1 last_tick=1 min errors_total=0"\n')
        executable(healthy / 'install-update.py', '#!/usr/bin/env python3\n')
        subprocess.run(['openssl', 'genrsa', '-out', str(self.key), '2048'], check=True, capture_output=True)
        (healthy / '.watchdog').mkdir()
        tick = subprocess.run(['bash', str(healthy / 'watchdog.sh')], env=self.env,
                              capture_output=True, text=True, timeout=120)
        self.assertEqual(tick.returncode, 0, tick.stderr)
        status = (healthy / '.watchdog/status.md').read_text()
        self.assertIn('app token: anwisa-implementer[bot] minted', status)
        self.assert_no_token(status, tick.stdout, tick.stderr, (healthy / '.watchdog/restarts.log').read_text())

    def test_a_broader_grant_is_refused(self):
        output = self.install()
        self.server.mode = 'broad'
        refused = self.run_helper(output, 'refresh')
        self.assertEqual(refused.returncode, 1)
        self.assertIn('broader or narrower than owner/rehearsal', refused.stdout)
        self.assertFalse((output / '.app-token/token.json').exists())
        self.assert_no_token(refused.stdout, refused.stderr)

    def test_refresh_refuses_missing_or_extra_permissions(self):
        output = self.install()
        mismatches = {
            **{f'missing {key}': {k: level for k, level in PERMISSIONS.items() if k != key}
               for key in PERMISSIONS},
            'extra permission': dict(PERMISSIONS, deployments='read'),
            'higher access level': dict(PERMISSIONS, statuses='write'),
            'lower access level': dict(PERMISSIONS, contents='read'),
            'read-only Actions grant': dict(PERMISSIONS, actions='read'),
        }
        for case, grant in mismatches.items():
            with self.subTest(case=case):
                self.server.granted_permissions = grant
                refused = self.run_helper(output, 'refresh')
                self.assertEqual(refused.returncode, 1)
                self.assertIn('broader or narrower than owner/rehearsal', refused.stdout)
                self.assertFalse((output / '.app-token/token.json').exists())
                self.assert_no_token(refused.stdout, refused.stderr)

    def test_render_receipt_and_bad_app_inputs(self):
        output = self.install()
        inputs = json.loads((output / 'render-inputs.json').read_text())
        self.assertEqual(inputs['app'], dict(APP, key_path=str(self.key), repository='owner/rehearsal'))
        self.assertEqual(json.loads((output / 'app.json').read_text()), inputs['app'])
        self.assertTrue(os.access(output / 'app-bin/gh', os.X_OK))
        spec = importlib.util.spec_from_file_location('drift', ROOT / 'install-drift.py')
        drift = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(drift)
        scratch = self.base / 'drift'
        scratch.mkdir()
        fresh = drift.render_receipt(ROOT, inputs, scratch)
        self.assertEqual((fresh / 'app.json').read_text(), (output / 'app.json').read_text())
        # Public onboarding uses --inputs; it must preserve the App as drift re-renders do.
        receipt_render = self.base / 'receipt-render'
        result = subprocess.run([sys.executable, '-B', str(ROOT / 'render.py'), '--inputs',
                                 str(output / 'render-inputs.json'), '--output', str(receipt_render)],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads((receipt_render / 'render-inputs.json').read_text()), inputs)
        self.assertEqual((receipt_render / 'app.json').read_text(), (output / 'app.json').read_text())
        self.assertTrue(os.access(receipt_render / 'app-bin/gh', os.X_OK))
        plain = json.loads((self.install(app=False, name='plain') / 'render-inputs.json').read_text())
        self.assertNotIn('app', plain)
        for bad in (dict(APP), dict(APP, key_path='relative.pem'), dict(APP, app_id='4242', key_path=str(self.key)),
                    dict(APP, slug='Bad Slug', key_path=str(self.key)), dict(APP, key_path=str(self.key), extra=1)):
            app_file = self.base / 'bad-app.json'
            app_file.write_text(json.dumps(bad))
            target = self.base / ('bad-' + secrets.token_hex(4))
            result = subprocess.run([sys.executable, '-B', str(ROOT / 'render.py'), '--repo', 'owner/x',
                                     '--dir', str(target), '--name', 'x', '--slots', '1',
                                     '--output', str(target), '--app-file', str(app_file), '--trusted-author', 'owner-login', '--trusted-author', 'reviewer-login', '--reviewer-login', 'reviewer-login'],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 2, bad)
            self.assertFalse(target.exists())


if __name__ == '__main__':
    unittest.main(verbosity=1)
