#!/usr/bin/env python3
"""Install update from green anwisa main. No model; prints names and SHAs only.

Only the operator starts an update: `install-update.py --install`. The
watchdog runs `--check` every tick; it asks GitHub at most once an hour and only reports a newer
green target in the status line that check.sh prints. It never renders, builds, drains or
installs. A target needs the pin channel's supplier-green rule. A change outside the template
roots moves only the anwisa/ clone; a template change re-renders the install from its own
render-inputs.json, backs up what it replaces and restarts Sortie, and rolls back by itself
when the restarted install is not healthy. A Sortie build change is built by the target's ci.py
before the idle check, shared through a locked cache, and installed with the template under the
same check.

Session admission: hooks/before_run.sh calls this script with --admit before every session.
It records the admission, then refuses (exit 75, a setup hold) while an install run checks idle
and replaces the install. That run sets the marker first, then requires no Sortie child process,
no recorded agent and no recent admission. Either the hook sees the marker or the run sees the
admission, so no session starts between the idle check and the replacement. A hook that exits
non-zero starts no session and withdraws its admission with --withdraw. A busy install is held:
the plain install run removes its marker, reports the running sessions and ends. The explicit
--version --wait mode used by anwisa-update instead holds that marker until sessions finish
naturally, then installs the requested green main SHA (including an older rollback).
"""
import argparse
from collections import deque
from contextlib import contextmanager
from datetime import date
import contextlib
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlencode

TEMPLATE_PATH = 'scripts/anwisa/mac'
TEMPLATE_PATHS = (TEMPLATE_PATH, 'scripts/sortie/mac')
# install-drift.py's health line, compared by the updater of the previously installed pin after
# it installs a new one. Every live install includes release 1, which accepts this English line.
NO_DIFFERENCES = 'no differences'
NO_DRIFT = 'installation - template: ' + NO_DIFFERENCES
MAX_CANDIDATES = 30
# A hook that passed admission has exited before Sortie spawns the agent; cover that gap.
ADMISSION_GRACE = 120
# A setup hold in the patched Sortie (mac4): the session is deferred without a failed-run charge.
SETUP_HOLD = 75
# The one way an update starts; the watchdog's status line names it.
OPERATOR = 'not installed until the operator runs install-update.py --install'


def module(directory, name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_'), directory / (name + '.py'))
    loaded = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(loaded)
    return loaded


def run(*args, timeout=120, **kwargs):
    result = subprocess.run(args, capture_output=True, text=True, timeout=timeout, **kwargs)
    if result.returncode:
        # Output may contain credential-bearing remote URLs or file contents. Never relay it.
        raise RuntimeError(Path(str(args[0])).name + ' failed (exit ' + str(result.returncode) + ')')
    return result.stdout.strip()


def short(sha):
    return sha[:7]


# Drop whole lines rather than risk retaining credential values in diagnostic output.
SENSITIVE = re.compile(r'(?i)([a-z][a-z0-9+.-]*://|www\.|token|secret|password|passwd|'
                       r'authorization|bearer|api[ _-]?key|private[ _-]?key|gh[pousr]_|github_pat_|'
                       r'sk-[a-z0-9]|AKIA[0-9A-Z])')


def build_failure(state):
    marker = state / 'build-failed'
    if not marker.exists():
        return None
    text = marker.read_text().strip()
    # Old updaters recorded only the SHA after one failure: allow their single retry too.
    if re.fullmatch(r'[0-9a-f]{40}', text):
        return dict(target=text, attempt=1, label='previous attempt')
    return json.loads(text)


class BuildFailed(Exception):
    pass


class ToolchainMissing(Exception):
    pass


class Updater:
    def __init__(self, directory, state, tick_timeout):
        self.dir, self.state, self.tick_timeout = Path(directory), Path(state), tick_timeout
        self.clone = self.dir / 'anwisa'
        self.notice = ''  # A second output line, not part of the status.
        self.drift = module(self.dir, 'install-drift')
        self.channel = module(self.dir, 'pin-channel')

    def git(self, *args, root=None):
        return run('git', '-C', str(root or self.clone), *args)

    def supplier_repo(self):
        # The configured URL, not get-url's insteadOf expansion.
        url = self.git('config', '--get', 'remote.origin.url')
        match = re.search(r'github\.com[:/]([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?/?$', url)
        if not match:
            raise RuntimeError('anwisa clone origin is not a GitHub repository')
        return match[1]

    def fetch_supplier(self, supplier):
        if supplier is None:
            supplier, remote = self.supplier_repo(), 'origin'
        else:
            if (not isinstance(supplier, str) or not re.fullmatch(r'[A-Za-z0-9-]+/[A-Za-z0-9_.-]+', supplier)
                    or supplier.split('/')[1] in ('.', '..')):
                raise ValueError('supplier must be a GitHub owner/name')
            remote = f'https://github.com/{supplier}.git'
        self.git('fetch', '--quiet', remote, 'main')
        return supplier

    def receipt(self):
        return json.loads((self.dir / 'render-inputs.json').read_text(encoding='utf-8'))

    def migrate_parking(self, inputs):
        """One-time repair of old dual-labelled parks, also on an already-current pin.

        Older updaters install this script; their next normal tick executes the
        migration. Keep the marker absent on any read/write failure so it retries.
        """
        marker = self.state / 'parking-labels-v1'
        if marker.exists():
            return
        pairs = {entry['role']: entry for entry in
                 json.loads((self.dir / 'label-names.json').read_text())['labels']}
        active = {pairs['active'][key].casefold() for key in ('legacy', 'anwisa')}
        stuck = {pairs['stuck'][key].casefold() for key in ('legacy', 'anwisa')}
        issues = {}
        for label in sorted(stuck):
            endpoint = 'repos/' + inputs['repo'] + '/issues?' + urlencode(
                {'state': 'open', 'labels': label, 'per_page': 100})
            pages = json.loads(run('gh', 'api', '--paginate', '--slurp', endpoint))
            for page in pages:
                for issue in page:
                    if issue.get('pull_request') or issue.get('state') != 'open':
                        continue
                    labels = {item['name'] for item in issue['labels']}
                    if any(name.casefold() in stuck for name in labels):
                        issues[issue['number']] = labels
        for number, labels in sorted(issues.items()):
            remove = sorted(name for name in labels if name.casefold() in active)
            if remove:
                run('gh', 'issue', 'edit', str(number), '--repo', inputs['repo'],
                    '--remove-label', ','.join(remove))
        marker.write_text(inputs['repo'] + '\n')

    def target(self, pin, supplier=None):
        """Newest commit after the pin with the pin channel's supplier-green rule."""
        supplier = self.fetch_supplier(supplier)
        # Only descendants of the pin: an update never moves an install back in history.
        candidates = self.git('rev-list', '--ancestry-path', '--max-count=' + str(MAX_CANDIDATES),
                              pin + '..FETCH_HEAD').splitlines()
        channel = self.channel.Channel(supplier, self.dir / 'repo', self.clone, self.state)
        return next((sha for sha in candidates
                     if channel.green(supplier, sha, self.channel.MAIN_CHECKS, supplier=True)), None), bool(candidates)

    def sortie_pids(self):
        pattern = str(self.dir / 'bin/sortie') + ' --log-format json .*' + str(self.dir / 'WORKFLOW.md')
        found = subprocess.run(['pgrep', '-f', pattern], capture_output=True, text=True, timeout=30)
        return {int(pid) for pid in found.stdout.split() if pid.isdigit()}

    def sessions(self):
        """Running or starting sessions of this install's Sortie; raises when unknown."""
        roots = self.sortie_pids()
        if not roots:
            return []
        try:
            with sqlite3.connect((self.dir / 'sortie.db').as_uri() + '?mode=ro', uri=True) as con:
                rows = con.execute('select issue_id, agent_pid from session_metadata').fetchall()
        except sqlite3.Error:
            # An unreadable inventory never means idle.
            raise RuntimeError('session state unavailable') from None
        ps = run('ps', '-A', '-o', 'pid=,ppid=')
        parents = {}
        for line in ps.splitlines():
            parts = line.split()
            if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
                parents[int(parts[0])] = int(parts[1])
        running = []
        for issue, agent in rows:
            pid = int(agent) if str(agent or '').isdigit() else None
            seen = set()
            # A stale row whose pid was reused by an unrelated process is not below Sortie.
            while pid in parents and pid not in roots and pid not in seen:
                seen.add(pid)
                pid = parents[pid]
            if pid in roots:
                running.append('#' + str(issue))
        cutoff = time.time() - ADMISSION_GRACE
        admitted = self.state / 'admitted'
        for record in sorted(admitted.iterdir()) if admitted.is_dir() else []:
            if record.stat().st_mtime >= cutoff and '#' + record.name not in running:
                running.append('#' + record.name)
        if not running and any(parent in roots for parent in parents.values()):
            # A before_run hook, or an agent Sortie has not recorded yet.
            running.append('starting')
        return sorted(running)

    @contextmanager
    def drained(self):
        """No new session is admitted while the marker names this live process."""
        marker = self.state / 'draining'
        marker.write_text(str(os.getpid()) + '\n')
        try:
            yield
        finally:
            marker.unlink(missing_ok=True)

    def template_at(self, pin):
        for relative in TEMPLATE_PATHS:
            probe = subprocess.run(['git', '-C', str(self.clone), 'cat-file', '-e',
                                    pin + ':' + relative + '/render.py'], capture_output=True, timeout=30)
            if probe.returncode == 0:
                return relative
        raise ValueError('pinned template missing')

    def binary_change(self, pin, target, changed):
        builds = [self.drift.build_version(self.git('show', sha + ':' + self.template_at(sha) + '/README.md'))
                  for sha in (pin, target)]
        # Relocation/renaming alone is safe only with identical patch names and blobs after the owned prefix rename.
        # Added, removed, renamed to another identity or modified patches require a build.
        patches = []
        for sha in (pin, target):
            entries = self.git('ls-tree', '-r', sha, '--', *TEMPLATE_PATHS).splitlines()
            patches.append(sorted(
                (line.split('\t', 1)[1].split('/mac/', 1)[1].replace('anwisa-', 'sortie-', 1),
                 line.split()[2]) for line in entries if line.endswith('.patch')))
        signing = []
        for sha in (pin, target):
            blobs = []
            for path in ('scripts/anwisa/ci.py', self.template_at(sha) + '/sign-sortie.py'):
                entry = self.git('ls-tree', sha, '--', path).split()
                blobs.append(entry[2] if entry else None)
            signing.append(blobs)
        return builds[0] != builds[1] or patches[0] != patches[1] or signing[0] != signing[1]

    @staticmethod
    def version_matches(binary, version):
        try:
            output = run(str(binary), '--version', timeout=10)
            return re.search(r'(?<![\w.-])' + re.escape(version) + r'(?![\w.-])', output) is not None
        except (OSError, RuntimeError, subprocess.SubprocessError):
            return False

    def failed_build(self, label, lines=()):
        tail = [line for line in lines if not SENSITIVE.search(line)]
        (self.state / 'build-failed.log').write_text(''.join(line + '\n' for line in tail), encoding='utf-8')
        return BuildFailed(label)

    def build(self, source):
        template = self.drift.template_path(source)
        version = self.drift.build_version((template / 'README.md').read_text(encoding='utf-8'))
        if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9.-]*', version):
            raise self.failed_build('build version')
        ci = source / 'scripts/anwisa/ci.py'
        digest = hashlib.sha256()
        signer = template / 'sign-sortie.py'
        for blob in [version.encode(), ci.read_bytes()] + ([signer.read_bytes()] if signer.exists() else []) + [
                p.name.encode() + b'\0' + p.read_bytes() for p in sorted(template.glob('*.patch'))]:
            digest.update(len(blob).to_bytes(8, 'big') + blob)
        cache = Path.home() / 'Library/Caches/anwisa/sortie-builds'
        cache.mkdir(parents=True, exist_ok=True)
        entry = cache / (version + '-' + digest.hexdigest()[:12])
        with (cache / (entry.name + '.lock')).open('a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            binary = entry / 'sortie'
            if self.version_matches(binary, version):
                self.sign_binary(binary, template)
                return binary
            for tool in ('python3.12', 'go', 'make'):
                if not shutil.which(tool):
                    raise ToolchainMissing(tool)
            with tempfile.TemporaryDirectory(prefix='.' + entry.name + '-', dir=cache) as scratch:
                work = Path(scratch)
                label = 'ci.py build'
                try:
                    result = subprocess.run(['python3.12', '-I', '-B', str(ci), 'build',
                                             '--output', str(work / 'build')],
                                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                            text=True, errors='replace', timeout=3600)
                    output = result.stdout
                except subprocess.TimeoutExpired as error:
                    result = None
                    output = error.stdout or b''
                    if isinstance(output, bytes):
                        output = output.decode('utf-8', errors='replace')
                except OSError:
                    raise self.failed_build(label) from None
                # Merge streams at capture so stderr stays inside its step, in order.
                tail, active = deque(maxlen=200), True
                for line in output.splitlines():
                    if line.startswith('::group::'):
                        tail.clear()
                        active = True
                        candidate = line.removeprefix('::group::')
                        label = (candidate if re.fullmatch(r'[A-Za-z0-9 .,_()+-]{1,120}', candidate)
                                 and not SENSITIVE.search(candidate) else 'ci.py build')
                    elif line == '::endgroup::':
                        active = False
                    elif active:
                        tail.append(line)
                if result is None or result.returncode:
                    if label == 'sign Sortie':
                        label = 'persistent signing; see Mac README for the owner keychain step'
                    raise self.failed_build(label, tail)
                built = work / 'build/bin/sortie'
                if not self.version_matches(built, version):
                    raise self.failed_build('binary version', tail)
                self.sign_binary(built, template)
                staged = work / 'entry'
                staged.mkdir()
                shutil.move(str(built), staged / 'sortie')
                # An invalid cached entry is discarded only once its replacement is ready.
                if entry.exists():
                    shutil.rmtree(entry)
                os.replace(staged, entry)
            return binary

    @staticmethod
    def sign_binary(binary, template):
        # Older rollback targets have no signer: retain the current signing policy.
        signer = template / 'sign-sortie.py'
        if not signer.exists():
            signer = Path(__file__).with_name('sign-sortie.py')
        if sys.platform == 'darwin':
            try:
                run(sys.executable, '-I', '-B', str(signer), str(binary))
            except (OSError, RuntimeError, subprocess.SubprocessError):
                raise BuildFailed('persistent signing; see Mac README for the owner keychain step') from None

    def render(self, inputs, target, scratch):
        scratch.mkdir()
        source = scratch / 'anwisa'
        run('git', 'clone', '--quiet', '--no-hardlinks', '--no-checkout', str(self.clone), str(source))
        self.git('checkout', '--quiet', '--detach', target, root=source)
        return self.drift.render_receipt(self.drift.template_path(source), dict(inputs, anwisa_pin=target), scratch)

    def write_receipt_pin(self, inputs, target):
        # The renderer's own receipt format, so install-drift.py still matches it.
        text = json.dumps(dict(inputs, anwisa_pin=target), indent=2) + '\n'
        self.place_text(self.dir / 'render-inputs.json', text)

    @staticmethod
    def place(source, target):
        # Replace by rename: a running watchdog.sh keeps reading its old inode.
        target.parent.mkdir(parents=True, exist_ok=True)
        temporary = target.with_name('.' + target.name + '.install-update')
        shutil.copy2(source, temporary)
        os.replace(temporary, target)

    @staticmethod
    def place_text(target, text):
        temporary = target.with_name('.' + target.name + '.install-update')
        temporary.write_text(text, encoding='utf-8')
        shutil.copymode(target, temporary)
        os.replace(temporary, target)

    def sortie(self, action):
        environment = {k: v for k, v in os.environ.items() if k not in ('SORTIE_ISSUE_ID', 'SORTIE_WORKSPACE')}
        return subprocess.run([str(self.dir / 'start-sortie.sh'), action], capture_output=True, text=True,
                              timeout=120, env=environment).returncode

    def started(self):
        """Start Sortie and return why it is not healthy, or None."""
        log = self.dir / 'sortie.log'
        offset = log.stat().st_size if log.exists() else 0
        self.sortie('start')
        deadline = time.monotonic() + self.tick_timeout
        while True:
            if not self.sortie_pids():
                return 'Sortie not running after restart'
            with log.open('rb') as stream:
                stream.seek(offset)
                if b'"msg":"tick completed"' in stream.read():
                    break
            if time.monotonic() > deadline:
                return 'no tick within ' + str(self.tick_timeout) + 's of restart'
            time.sleep(2)
        drift = subprocess.run([sys.executable, '-B', str(self.dir / 'install-drift.py')],
                               capture_output=True, text=True, timeout=120)
        line = drift.stdout.strip()
        if line != NO_DRIFT:
            return 'install-drift ' + (line.split(': ', 1)[1] if ': ' in line else 'failed')
        if not self.sortie_pids():
            return 'Sortie exited after its first tick'
        return None

    def permissions(self, moment):
        """The installed permissions.py's line, if any. It never decides whether an update stands."""
        script = self.dir / 'permissions.py'
        if not script.is_file():
            return ''  # An older install, or a rollback to one.
        try:
            return run(sys.executable, '-B', str(script), moment)
        except (OSError, RuntimeError, subprocess.SubprocessError):
            return 'macOS permissions: check failed'

    def backup_dir(self, target):
        stem = 'backup-' + date.today().isoformat() + '-' + short(target)
        path, number = self.dir / stem, 1
        while path.exists():
            number += 1
            path = self.dir / (stem + '-' + str(number))
        return path

    @staticmethod
    def schema(database):
        """The database's newest Sortie migration; None when it has none."""
        try:
            with contextlib.closing(sqlite3.connect(database.as_uri() + '?mode=ro', uri=True)) as con:
                return con.execute('select max(version) from schema_migrations').fetchone()[0]
        except sqlite3.Error:
            return None

    def save_database(self, backup):
        """Keep the stopped install's database: a new binary migrates it, and an older one then refuses it."""
        live = self.dir / 'sortie.db'
        if not live.is_file():
            return
        # Only a complete copy may ever replace the live one, so it gets its name last.
        with tempfile.TemporaryDirectory(prefix='.database-', dir=backup) as partial:
            copied = Path(partial) / 'sortie.db'
            with contextlib.closing(sqlite3.connect(live)) as source, \
                    contextlib.closing(sqlite3.connect(copied)) as copy:
                source.backup(copy)
            os.replace(copied, backup / 'sortie.db')

    def restore_database(self, backup):
        """Undo a migration on rollback; return why it could not, or ''.

        An unmigrated database stays: it holds the newest run history.
        """
        saved, live = backup / 'sortie.db', self.dir / 'sortie.db'
        if self.schema(saved) in (None, self.schema(live)):
            return ''
        # The live file needs its write-ahead log until the complete copy is there to replace both.
        copied = live.with_name('.sortie.db.install-update')
        try:
            shutil.copy2(saved, copied)
            for suffix in ('-wal', '-shm'):
                live.with_name(live.name + suffix).unlink(missing_ok=True)
            os.replace(copied, live)
        except OSError as error:
            return '; sortie.db NOT restored (' + type(error).__name__ + '), copy it from ' + backup.name
        return ''

    @staticmethod
    def files(root):
        return {p.relative_to(root) for p in root.rglob('*') if p.is_file()}

    def install(self, pin, target, previous, fresh, binary=None):
        if binary is not None:
            self.place(binary, fresh / 'bin/sortie')
            self.sign_binary(fresh / 'bin/sortie', fresh)
        files = sorted(self.files(fresh))
        replaced = [r for r in files if (self.dir / r).is_file() and
                    ((binary is not None and r == Path('bin/sortie')) or
                     (self.dir / r).read_bytes() != (fresh / r).read_bytes() or
                     (self.dir / r).stat().st_mode & 0o777 != (fresh / r).stat().st_mode & 0o777)]
        new = [r for r in files if not (self.dir / r).exists()]
        # Managed at the pin, gone at the target: a retired script must stop running. Files
        # outside both rendered sets (data, secrets, local state) are never touched.
        retired = sorted(r for r in self.files(previous) - set(files) if (self.dir / r).is_file())
        backup = self.backup_dir(target)
        backup.mkdir()
        try:
            for relative in replaced + retired:
                (backup / relative).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(self.dir / relative, backup / relative)
                if relative == Path('bin/sortie'):
                    self.sign_binary(backup / relative, fresh)
        except BuildFailed:
            # Nothing live has changed; discard this incomplete backup before retrying.
            shutil.rmtree(backup)
            raise
        (backup / 'anwisa-pin.prev').write_text(pin + '\n')
        (backup / 'new-files.txt').write_text(''.join(r.as_posix() + '\n' for r in new))
        (backup / 'retired-files.txt').write_text(''.join(r.as_posix() + '\n' for r in retired))
        self.permissions('--before')
        self.sortie('stop')
        try:
            if binary is not None:
                self.save_database(backup)
                version = self.drift.build_version(
                    (self.drift.template_path(self.clone) / 'README.md').read_text(encoding='utf-8'))
                self.place(backup / 'bin/sortie', self.dir / ('bin/sortie-' + version))
            for relative in replaced + new:
                self.place(fresh / relative, self.dir / relative)
            for relative in retired:
                (self.dir / relative).unlink()
            self.git('checkout', '--quiet', '--detach', target)
            failure = self.started()
        except (OSError, RuntimeError, sqlite3.Error, subprocess.SubprocessError) as error:
            failure = 'install step failed (' + type(error).__name__ + ')'
        if not failure:
            self.notice = self.permissions('--after')
            return 'install update: ' + short(target) + ' installed; backup ' + backup.name
        self.sortie('stop')
        for relative in replaced + retired:
            self.place(backup / relative, self.dir / relative)
        for relative in new:
            (self.dir / relative).unlink(missing_ok=True)
        unrestored = self.restore_database(backup)
        self.git('checkout', '--quiet', '--detach', pin)
        (self.state / 'failed-target').write_text(target + '\n')
        self.sortie('start')
        restored = 'running' if self.sortie_pids() else 'NOT running, watchdog restarts it'
        return ('install update: rolled back: ' + failure + '; ' + short(pin) + ' restored from ' +
                backup.name + ' (Sortie ' + restored + '); ' + short(target) + ' skipped' + unrestored)

    def newest(self, pin, supplier=None):
        """The green target, or None and the status line that says why there is none."""
        target, newer = self.target(pin, supplier)
        if not target:
            return None, ('install update: current at ' + short(pin) +
                          ('; newer anwisa main not green yet' if newer else ''))
        failed = self.state / 'failed-target'
        if failed.exists() and failed.read_text().strip() == target:
            return None, ('install update: ' + short(pin) + ' kept; ' + short(target) +
                          ' was rolled back, waiting for a newer green main')
        failure = build_failure(self.state)
        if failure and failure['target'] == target and failure['attempt'] >= 2:
            return None, ('install update: ' + short(target) +
                          ' build failed (' + failure['label'] + '); held, waiting for a newer green main')
        return target, None

    def check(self):
        """The watchdog's read-only report: renders, builds, drains and installs nothing."""
        inputs = self.receipt()
        try:
            self.drift.validate_pin(self.dir, inputs)
        except ValueError:
            return 'install update: held (anwisa clone is not the clean pinned checkout)'
        target, message = self.newest(inputs['anwisa_pin'], inputs.get('anwisa_repo'))
        return message or ('install update: ' + short(target) + ' available; ' + OPERATOR)

    def explicit_target(self, version, supplier=None):
        """An operator may also roll back, but only to verified supplier main."""
        if not re.fullmatch('[0-9a-f]{40}', version):
            raise RuntimeError('version must be a full SHA on anwisa main')
        supplier = self.fetch_supplier(supplier)
        if version not in self.git('rev-list', 'FETCH_HEAD').splitlines():
            raise RuntimeError('version is not on anwisa main')
        channel = self.channel.Channel(supplier, self.dir / 'repo', self.clone, self.state)
        if not channel.green(supplier, version, self.channel.MAIN_CHECKS, supplier=True):
            raise RuntimeError('version does not have green required checks')
        return version

    def tick(self, version=None, wait=False, supplier_override=None):
        """One operator install run: it installs only on an idle install, then ends."""
        inputs = self.receipt()
        pin = inputs['anwisa_pin']
        try:
            template = self.drift.validate_pin(self.dir, inputs)
        except ValueError:
            return 'install update: held (anwisa clone is not the clean pinned checkout)'
        self.migrate_parking(inputs)
        supplier = supplier_override if supplier_override is not None else inputs.get('anwisa_repo')
        target, message = (self.explicit_target(version, supplier), None) if version else self.newest(pin, supplier)
        if message:
            return message
        changed = self.git('diff', '--name-only', pin, target, '--', *TEMPLATE_PATHS, 'scripts/anwisa/ci.py').splitlines()
        build_failed = self.state / 'build-failed'
        failure = build_failure(self.state)
        if failure and failure['target'] != target:
            build_failed.unlink(missing_ok=True)
        attempt = failure['attempt'] if failure and failure['target'] == target else 0
        binary_change = self.binary_change(pin, target, changed)
        # An intended local exception must become a render input first; never overwrite it.
        drift = self.drift.compare(self.dir, inputs, template)
        if drift != NO_DIFFERENCES:
            return 'install update: held (install differs from its template: ' + drift + ')'
        next_inputs = dict(inputs, anwisa_repo=supplier_override) if supplier_override is not None else inputs
        if target == pin:
            if next_inputs != inputs:
                self.write_receipt_pin(next_inputs, target)
            return 'install update: ' + short(pin) + ' installed (already current)'
        with tempfile.TemporaryDirectory(prefix='sortie-update-') as scratch:
            binary = None
            if changed:
                # Render before the marker: intake pauses only for the replacement itself.
                previous = self.render(inputs, pin, Path(scratch) / 'previous')
                fresh = self.render(next_inputs, target, Path(scratch) / 'target')
                if binary_change:
                    try:
                        binary = self.build(Path(scratch) / 'target/anwisa')
                        build_failed.unlink(missing_ok=True)
                    except ToolchainMissing as error:
                        return 'install update: ' + short(target) + ' held (build toolchain missing: ' + str(error) + ')'
                    except BuildFailed as error:
                        if 'persistent signing' not in str(error):
                            build_failed.write_text(json.dumps(dict(target=target, attempt=attempt + 1,
                                                                   label=str(error))) + '\n')
                        outcome = ('held, waiting for a newer green main' if attempt >= 1 else
                                   'held; the next install run retries once')
                        if 'persistent signing' in str(error):
                            outcome = 'held'
                        return 'install update: ' + short(target) + ' build failed (' + str(error) + '); ' + outcome
            with self.drained():
                # Idle is established here, at the replacement boundary, after the marker.
                while True:
                    try:
                        running = self.sessions()
                    except RuntimeError:
                        return 'install update: ' + short(target) + ' held (session state unavailable)'
                    if not running or not wait:
                        break
                    # Keep the existing admission marker live until sessions finish naturally.
                    # No Sortie stop occurs before this loop has established idle.
                    time.sleep(2)
                if running:
                    # No drain outlives this run: intake reopens when the marker goes, and the
                    # operator runs the install again once these sessions have ended.
                    return 'install update: ' + short(target) + ' held (session running: ' + ' '.join(running) + ')'

                if not changed:
                    # Roles and shared scripts only: the process and the rendered files stay as they are.
                    self.git('checkout', '--quiet', '--detach', target)
                    self.write_receipt_pin(next_inputs, target)
                    return 'install update: ' + short(target) + ' installed (anwisa clone only)'
                try:
                    return self.install(pin, target, previous, fresh, binary)
                except BuildFailed:
                    return ('install update: ' + short(target) +
                            ' held (persistent signing; see Mac README for the owner keychain step)')


def admission(state):
    name = re.sub(r'[^A-Za-z0-9_.-]', '_', os.environ.get('SORTIE_ISSUE_IDENTIFIER') or 'unknown')
    return state / 'admitted' / (name.lstrip('.') or 'unknown')


def replacing(state):
    """An install run checks idle or replaces the install now."""
    try:
        updater = int((state / 'draining').read_text().split()[0])
        os.kill(updater, 0)
    except (OSError, ValueError, IndexError):
        # No marker, or one left by a killed updater: never block intake on it.
        return False
    return True


def admit(state):
    """before_run admission: record first, then refuse while an install run replaces the install."""
    record = admission(state)
    record.parent.mkdir(parents=True, exist_ok=True)
    record.touch()
    # A drain file an older updater left behind is not read: only a live install run holds intake.
    if not replacing(state):
        return 0
    record.unlink(missing_ok=True)
    print('install update in progress; session deferred', file=sys.stderr)
    return SETUP_HOLD


def main():
    directory = Path(os.path.abspath(__file__)).parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--state', help='Runtime state directory (defaults to the selected install)')
    parser.add_argument('--tick-timeout', type=int, default=300, help='Seconds to wait for a fresh tick')
    parser.add_argument('--directory', type=Path, default=directory,
                        help='Install to update (also supports older installed updater versions)')
    parser.add_argument('--version', help='Explicit green SHA on main, including a rollback')
    parser.add_argument('--supplier', help='GitHub owner/name to record with a successful install')
    parser.add_argument('--wait', action='store_true', help='Hold admission until existing sessions finish')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--check', action='store_true',
                      help="Default. The watchdog's hourly report of a newer green target; changes nothing")
    mode.add_argument('--install', action='store_true',
                      help='The operator starts one update now; it installs only on an idle install')
    mode.add_argument('--admit', action='store_true', help='Session admission for hooks/before_run.sh')
    mode.add_argument('--withdraw', action='store_true',
                      help='Withdraw the admission of a hooks/before_run.sh that exited non-zero')
    args = parser.parse_args()
    if (args.version or args.wait or args.supplier) and not args.install:
        parser.error('version, wait and supplier require --install')
    args.state = args.state or str(args.directory / '.watchdog/install-update')
    directory = args.directory
    if args.admit:
        # Runs inside Sortie's hook environment and never takes the updater's lock.
        raise SystemExit(admit(Path(args.state)))
    if args.withdraw:
        # A deferred or failed setup starts no session; its retries must not hold an update.
        admission(Path(args.state)).unlink(missing_ok=True)
        return
    if os.environ.get('SORTIE_ISSUE_ID') or os.environ.get('SORTIE_WORKSPACE'):
        parser.exit(3, 'install update: refused inside a Sortie agent session\n')
    state = Path(args.state)
    state.mkdir(parents=True, exist_ok=True)
    with (state / 'lock').open('w') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            if args.install:
                parser.exit(1, 'install update: another updater run holds the lock; nothing done\n')
            return
        # The durable drain and wait clock of older updaters: nothing reads or writes them now.
        for name in ('drain', 'waiting'):
            (state / name).unlink(missing_ok=True)
        last, status, notice = state / 'last-check', state / 'status', ''
        if not args.install:
            try:
                age = time.time() - float(last.read_text())
            except (OSError, ValueError):
                age = None
            # A time in the future (a hand-set hold) is no recent check.
            if age is not None and 0 <= age < 3600:
                return
            last.write_text(str(time.time()))
        try:
            # The path as the watchdog names it: start-sortie.sh and pgrep match unresolved paths.
            updater = Updater(directory, state, args.tick_timeout)
            message = updater.tick(args.version, args.wait, args.supplier) if args.install else updater.check()
            notice = updater.notice
        except (OSError, ValueError, KeyError, TypeError, RuntimeError,
                subprocess.SubprocessError, sqlite3.Error) as error:
            # Only this module's and the pin channel's RuntimeErrors carry fixed, safe text.
            detail = str(error) if isinstance(error, RuntimeError) else type(error).__name__
            message = 'install update: held (' + detail + '); inspect install-update'
        status.write_text(message + '\n')
        print(message)
        if notice:
            print(notice)
        if args.version and (' installed' not in message or updater.receipt()['anwisa_pin'] != args.version):
            raise SystemExit(1)


if __name__ == '__main__':
    main()
