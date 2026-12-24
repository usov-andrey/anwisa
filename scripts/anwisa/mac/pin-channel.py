#!/usr/bin/env python3
"""Shared pin generation and supplier CI checks for anwisa-update; no scheduled entry point."""
from contextlib import contextmanager
import json
from pathlib import Path
import re
import subprocess
import tempfile
import sys

MANIFEST = '.anwisa/factory.json'
LEGACY = '.github/workflows/anwisa-pin-bump.yml'
# The status can turn green before full verify finishes: require its successful job too.
# Supplier reads ignore cancelled no-op runs; the status still rejects real cancellations.
MAIN_CHECKS = {('verify-main-hourly', -1), ('verify-main', 15368)}


def run(*args, cwd=None):
    # The wrapper bounds migration/onboard PowerShell processes.
    command = ([sys.executable, '-B', str(Path(__file__).with_name('pwsh-startup.py')),
                '--timeout', '120', *args[1:]]
               if args[0] == 'pwsh' else args)
    # Each pwsh attempt retains its original 120s bound inside the wrapper, so
    # timing out kills pwsh itself rather than abandoning a generator child.
    result = subprocess.run(command, cwd=cwd, capture_output=True, text=True,
                            timeout=245 if args[0] == 'pwsh' else 120)
    if result.returncode:
        # Command output can contain credential-bearing remote URLs. Never relay it.
        raise RuntimeError(args[0] + ' failed (exit ' + str(result.returncode) + ')')
    return result.stdout.strip()


def safe_path(path):
    p = Path(path)
    return bool(path) and not p.is_absolute() and '..' not in p.parts and '.git' not in p.parts


class Channel:
    def __init__(self, repo, checkout, supplier, state):
        self.repo, self.checkout, self.supplier, self.state = repo, Path(checkout), Path(supplier), Path(state)

    def gh(self, *args):
        return run('gh', *args)

    def api(self, endpoint):
        return json.loads(self.gh('api', endpoint))

    def pages(self, endpoint):
        return json.loads(self.gh('api', '--paginate', '--slurp', endpoint))

    def git(self, *args, root=None):
        return run('git', '-C', str(root or self.checkout), *args)

    def green(self, repo, sha, required, *, supplier=False):
        return self.ci_state(repo, sha, required, supplier=supplier) == 'green'

    def ci_state(self, repo, sha, required, *, supplier=False):
        """Required results only: missing/running holds a PR; terminal failure releases it."""
        statuses = [s for page in self.pages(f'repos/{repo}/commits/{sha}/statuses?per_page=100') for s in page]
        runs = [c for page in self.pages(f'repos/{repo}/commits/{sha}/check-runs?per_page=100')
                for c in page['check_runs']]
        pending = False
        for context, app in required:
            classic = [s for s in statuses if s['context'] == context]
            if classic:
                state = max(classic, key=lambda s: s['id'])['state']
                if state in ('failure', 'error'):
                    return 'red'
                pending |= state != 'success'
            matching = [c for c in runs if c['name'] == context and
                        (app in (None, -1) or c['app']['id'] == app) and c['head_sha'] == sha]
            if supplier and (context, app) == ('verify-main', 15368):
                # The already-checked guard cancels a no-op run after a verified push.
                # Keep queued/running runs: early fast-recheck success is not full verify.
                matching = [c for c in matching if c['conclusion'] != 'cancelled']
            # Completed non-success results cannot satisfy protection; running/missing
            # checks must not be mistaken for a failure when choosing an open target.
            if matching:
                latest = max(matching, key=lambda c: c['id'])
                if latest['status'] == 'completed':
                    if latest['conclusion'] != 'success':
                        return 'red'
                else:
                    pending = True
            else:
                # The statuses endpoint is bound to sha; individual REST status objects have
                # no sha field. Check runs carry head_sha and must match it explicitly. As in
                # branch protection, a commit status satisfies an app-bound context too; a
                # check run from another app never matched above.
                pending |= not classic
        return 'pending' if pending else 'green'

    @contextmanager
    def tree(self, source, sha):
        with tempfile.TemporaryDirectory(prefix='anwisa-pin-') as tmp:
            root = Path(tmp) / 'tree'
            run('git', 'clone', '--quiet', '--no-hardlinks', '--no-checkout', str(source), str(root))
            self.git('checkout', '--quiet', '--detach', sha, root=root)
            yield root

    def migrations(self, supplier):
        path = supplier / 'scripts/migrations/pin.json'
        entries = json.loads(path.read_text()) if path.exists() else []
        for entry in entries:
            if not safe_path(entry['script']) or not entry['script'].startswith('scripts/migrations/'):
                raise RuntimeError('invalid migration script')
            if not all(safe_path(p) for p in entry['files']):
                raise RuntimeError('invalid migration file list')
        return entries

    def generate(self, root, supplier, target):
        manifest = json.loads((root / MANIFEST).read_text())
        if manifest.get('targetRepo') != self.repo:
            raise RuntimeError('manifest repository mismatch')
        onboard = supplier / 'scripts/onboard.ps1'
        source = onboard.read_text(encoding='utf-8-sig')
        # Let an App-mode manifest move only to a renderer that understands its access settings.
        if (manifest.get('anwisaAccess') or {}).get('mode') == 'app' and '[string]$AnwisaAccess' not in source:
            raise RuntimeError('target pin cannot render anwisaAccess app workflows')
        # Migrations may change gate-set/configuration inputs. Render from their resulting
        # manifest in this same PR, not one pin later.
        for entry in self.migrations(supplier):
            run('pwsh', '-NoProfile', '-File', str(supplier / entry['script']), '-TargetPath', str(root))
        if '[switch]$GenerateOnly' in source:
            run('pwsh', '-NoProfile', '-File', str(onboard), '-AnwisaRepo', self.upstream,
                '-TargetRepo', self.repo, '-TargetPath', str(root), '-Pin', target, '-GenerateOnly')
        else:
            # Rollback to a pre-channel SHA uses that SHA's own rendering functions.
            run('pwsh', '-NoProfile', '-File', str(Path(__file__).with_name('pin-render-legacy.ps1')),
                '-Supplier', str(supplier), '-TargetPath', str(root), '-Pin', target)
        allowed = self.generated_paths(supplier)
        self.git('add', '--all', root=root)
        changed = self.git('diff', '--cached', '--name-only', root=root).splitlines()
        if not set(changed) <= allowed:
            raise RuntimeError('generator changed a file outside the declared list')
        # A consumer-owned workflow keeps its own lines and header; only the anwisa pin may move.
        owned = manifest.get('ownedWorkflows') or []
        if json.loads((root / MANIFEST).read_text()).get('ownedWorkflows') != manifest.get('ownedWorkflows'):
            raise RuntimeError('generator changed the ownedWorkflows declaration')
        for path in changed:
            if path in owned:
                if not self.pin_only(root, path, manifest.get('pin'), target):
                    raise RuntimeError('generator changed a consumer-owned workflow beyond its pin: ' + path)
                continue
            if path not in {MANIFEST, LEGACY} and path not in {
                    p for m in self.migrations(supplier) for p in m['files']}:
                if "Generated by anwisa's scripts/onboard.ps1" not in (root / path).read_text():
                    raise RuntimeError('generated file missing header')
        return self.git('write-tree', root=root)

    def pin_only(self, root, path, pin, target):
        """True when an owned file is its HEAD bytes with every exact `pin` text set to target.

        The same replacement as Update-OwnedWorkflowPins in scripts/onboard.ps1.
        """
        old = subprocess.run(['git', '-C', str(root), 'show', 'HEAD:' + path], capture_output=True,
                             timeout=120).stdout
        pin, target = (pin or '').encode('ascii'), target.encode('ascii')
        return bool(pin) and pin in old and (root / path).read_bytes() == old.replace(pin, target)

    def generated_paths(self, supplier):
        return {MANIFEST, '.github/workflows/anwisa-gates.yml', '.github/workflows/pr-body.yml', LEGACY} | {
            path for migration in self.migrations(supplier) for path in migration['files']}
