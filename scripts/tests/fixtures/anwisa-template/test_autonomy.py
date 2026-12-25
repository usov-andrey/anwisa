"""Autonomy through the real poll and installed creation command; no live writes."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

REPO = Path(sys.argv.pop(1)).resolve()


def module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    loaded = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(loaded)
    return loaded


# Model the gh transport, including persisted partial writes across CLI invocations.
GH = '''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
from urllib.parse import unquote, urlparse, parse_qs
p=Path(os.environ['CHILD_FIXTURE']); s=json.loads(p.read_text())
args=sys.argv[1:]; path=args[1]; method=args[args.index('--method')+1]
payload=json.load(sys.stdin) if '--input' in args else None
s['calls'].append([method,path,payload])
route=urlparse(path).path.split('/')[3:]; query=parse_qs(urlparse(path).query)
rows=s['issues']; result=None; fail=False
if route==['issues']:
 if method=='POST':
  result=dict(payload,number=8,id=800,state='open',html_url='https://github.com/owner/repo/issues/8')
  result['labels']=[{'name':x} for x in result['labels']]; rows.append(result)
 else: result=rows if query.get('page',['1'])==['1'] else []
else:
 n=int(route[1]); row=next(r for r in rows if r['number']==n)
 if len(route)==2: result=row
 elif route[2]=='dependencies':
  edges=s['edges'].setdefault(str(n),[])
  if method=='POST':
   if s.get('fail_dependency'): fail=True
   else: edges.append(payload['issue_id'])
  else: result=[{'id':x} for x in edges]
 elif route[2]=='labels':
  if method=='POST':
   for name in payload['labels']:
    if {'name':name} not in row['labels']: row['labels'].append({'name':name})
  if method=='DELETE': row['labels']=[x for x in row['labels'] if x['name']!=unquote(route[3])]
p.write_text(json.dumps(s))
if fail: sys.exit(1)
print(json.dumps(result))
'''


# A made-up consumer parser that answers as a strict intake does: one "## Acceptance" heading
# with one yaml block holding at least one criterion.
PARSER = r'''import re, sys
body = sys.stdin.read()
headings = re.findall(r'^## Acceptance[ \t]*$', body, re.M)
section = body.split('\n## Acceptance\n', 1)[1].split('\n## ', 1)[0] if len(headings) == 1 else ''
blocks = re.findall(r'^```yaml\n(.*?)^```', section, re.M | re.S)
errors = []
if len(headings) != 1 or len(blocks) != 1:
    errors.append('Expected exactly one ## Acceptance section with one fenced yaml block.')
if not (blocks and re.search(r'^  - id: ', blocks[0], re.M)):
    errors.append('- acceptance must contain at least one criterion')
print('\n'.join(errors), file=sys.stderr)
sys.exit(1 if errors else 0)
'''

YAML = "```yaml\nacceptance:\n  - id: AC-1\n    text: 'Child work is done.'\n    level: pr\n    check: ci\n```\n"
VALID = "## Defect\n\nChild work.\n\n## Acceptance criteria\n\n- **AC-1:** Child work is done.\n\n## Acceptance\n\n" + YAML
# The rejected shape: the yaml block sits under "## Acceptance criteria" and "## Acceptance" is absent.
CRITERIA_ONLY = "## Defect\n\nChild work.\n\n## Acceptance criteria\n\n" + YAML


class Autonomy(unittest.TestCase):
    @unittest.skipUnless(os.environ.get('SORTIE_SOURCE_DIR'), 'template CI supplies pinned upstream and Go')
    def test_real_poll_with_both_install_label_sets(self):
        ci = module('autonomy_ci', REPO / 'scripts/anwisa/ci.py')
        render = module('autonomy_render', ci.TEMPLATE / 'render.py')
        with tempfile.TemporaryDirectory(prefix='sortie-autonomy-') as scratch:
            scratch = Path(scratch)
            output = scratch / 'source'
            original = ci.run
            def patch_step(label, args, **kwargs):
                if args[0] == 'git':
                    original(label, args, **kwargs)
            with mock.patch.object(ci, 'run', patch_step):
                ci.build(Path(os.environ['SORTIE_SOURCE_DIR']), output)
            for written in ('legacy', 'anwisa'):
                install = scratch / written
                render.render(install, repo='owner/repo', directory=str(install), name=written,
                              slots=1, written_labels=written, trusted_authors=['owner-login', 'reviewer-login'], reviewer_login='reviewer-login')
                result = subprocess.run(['go', 'test', './internal/orchestrator', '-count=1',
                                         '-timeout=90s', '-v', '-run', '^TestNativeBlockerResume$'],
                                        cwd=output, capture_output=True, text=True, timeout=120,
                                        env=dict(os.environ, SORTIE_TEMPLATE_WORKFLOW=str(install / 'WORKFLOW.md')))
                self.assertEqual(result.returncode, 0, written + '\n' + result.stdout + result.stderr)
                self.assertIn('--- PASS: TestNativeBlockerResume', result.stdout)

    def test_rendered_creation_and_recovery(self):
        render = module('child_render', REPO / 'scripts/anwisa/mac/render.py')
        with tempfile.TemporaryDirectory(prefix='queue-child-') as scratch:
            scratch = Path(scratch)
            tools = scratch / 'tools'; tools.mkdir()
            gh = tools / 'gh'; gh.write_text(GH); gh.chmod(0o755)
            state_path = scratch / 'state.json'
            body = scratch / 'body.md'; body.write_text('Unmet criterion and exact resume action.')
            plain = scratch / 'plain'; plain.mkdir()
            subprocess.run(['git', 'init', '-q', str(plain)], check=True)
            for name, written in [('anwisa', 'legacy'), ('golden', 'legacy'), ('readability', 'anwisa')]:
                install = scratch / name
                render.render(install, repo='owner/repo', directory=str(install), name=name, slots=1,
                              written_labels=written,
                              trusted_authors=['owner-login', 'reviewer-login'], reviewer_login='reviewer-login')
                active = 'anwisa:sortie' if written == 'legacy' else 'anwisa:active'
                stuck = 'anwisa:sortie-stuck' if written == 'legacy' else 'anwisa:stuck'
                workflow = (install / 'WORKFLOW.md').read_text()
                self.assertIn('python3 '+str(install / 'queue-child.py')+' --parent', workflow)
                self.assertNotIn('remainder issue without a queue label', workflow)
                self.assertIn('queue-child.py', (install / 'prompts/decide.md').read_text())
                self.assertIn('queue-child.py', (install / 'hooks/reaction-triage.sh').read_text())
                for kind, wait, fail in [('remainder', [], False), ('prerequisite', [], False),
                                         ('remainder', ['--ready'], False), ('remainder', [], True),
                                         ('remainder', [], 'closed'), ('remainder', [], 'missing')]:
                    with self.subTest(install=name, kind=kind, wait=wait, fail=fail):
                        milestone = None if fail == 'missing' else dict(number=13, title='Stage',
                            state='closed' if fail == 'closed' else 'open')
                        failure = fail is True
                        state = dict(issues=[dict(number=7,id=700,state='open',labels=[{'name':active}], milestone=milestone)],
                                     calls=[], edges={}, fail_dependency=failure)
                        state_path.write_text(json.dumps(state))
                        command = [sys.executable, '-B', str(install / 'queue-child.py'), '--parent','7',
                                   '--kind',kind,'--title','Child work','--body-file',str(body),*wait]
                        env = dict(os.environ, PATH=str(tools)+os.pathsep+os.environ['PATH'], CHILD_FIXTURE=str(state_path))
                        result = subprocess.run(command, capture_output=True, text=True, env=env, timeout=30, cwd=plain)
                        self.assertEqual(result.returncode, 1 if failure else 0, result.stderr)
                        state = json.loads(state_path.read_text())
                        created = [c for c in state['calls'] if c[:2]==['POST','repos/owner/repo/issues']]
                        self.assertEqual(len(created),1)
                        self.assertEqual(created[0][2]['labels'],[active,stuck])
                        self.assertEqual(created[0][2]['assignees'],[])
                        self.assertNotIn('no-roadmap', created[0][2]['labels'])
                        if milestone and milestone['state'] == 'open':
                            self.assertEqual(created[0][2]['milestone'], 13)
                        else:
                            self.assertNotIn('milestone', created[0][2])
                            self.assertIn(f"source #{state['issues'][0]['number']} is " + ('missing' if milestone is None else 'closed'), result.stderr)
                            self.assertIn('controller assignment required', result.stderr)
                        if failure:
                            self.assertEqual(state['issues'][1]['labels'],[{'name':active},{'name':stuck}])
                            state['fail_dependency']=False; state_path.write_text(json.dumps(state))
                            result=subprocess.run(command,capture_output=True,text=True,env=env,timeout=30,cwd=plain)
                            self.assertEqual(result.returncode,0,result.stderr)
                            state=json.loads(state_path.read_text())
                        self.assertEqual(state['issues'][1]['labels'],[{'name':active}])
                        expected = {'7':[800]} if kind=='prerequisite' else ({'8':[700]} if not wait else {})
                        self.assertEqual(state['edges'],expected)
                        self.assertEqual(len([c for c in state['calls'] if c[:2]==['POST','repos/owner/repo/issues']]),1)
                        # Dependency creation must precede removal of the temporary hold.
                        verbs=[c[0] for c in state['calls']]
                        self.assertEqual(verbs[-1],'DELETE')
                        if not wait:
                            edge_calls=[i for i,c in enumerate(state['calls']) if c[0]=='POST' and '/dependencies/' in c[1]]
                            self.assertLess(edge_calls[-1],len(verbs)-1)

    def test_acceptance_parser_gates_filing(self):
        render = module('child_parser_render', REPO / 'scripts/anwisa/mac/render.py')
        with tempfile.TemporaryDirectory(prefix='queue-child-parser-') as scratch:
            scratch = Path(scratch)
            tools = scratch / 'tools'; tools.mkdir()
            gh = tools / 'gh'; gh.write_text(GH); gh.chmod(0o755)
            state_path = scratch / 'state.json'
            install = scratch / 'install'
            render.render(install, repo='owner/repo', directory=str(install), name='anwisa', slots=1,
                          written_labels='anwisa', trusted_authors=['owner-login'], reviewer_login='owner-login')
            checked = scratch / 'checked'; plain = scratch / 'plain'
            for root in (checked, plain):
                subprocess.run(['git', 'init', '-q', str(root)], check=True)
            (checked / 'tools').mkdir(); (checked / 'tools/check.py').write_text(PARSER)
            (checked / '.anwisa').mkdir()
            (checked / '.anwisa/handoff.json').write_text(json.dumps(
                {'acceptance_command': [sys.executable, '-I', 'tools/check.py']}))
            (checked / 'docs').mkdir()
            env = dict(os.environ, PATH=str(tools)+os.pathsep+os.environ['PATH'], CHILD_FIXTURE=str(state_path))

            def file(text, cwd):
                body = scratch / 'body.md'; body.write_text(text)
                state_path.write_text(json.dumps(dict(issues=[dict(number=7, id=700, state='open',
                    labels=[{'name': 'anwisa:active'}], milestone=dict(number=13, title='Stage', state='open'))],
                    calls=[], edges={})))
                result = subprocess.run([sys.executable, '-B', str(install / 'queue-child.py'), '--parent', '7',
                                         '--kind', 'remainder', '--title', 'Child work', '--body-file', str(body)],
                                        capture_output=True, text=True, env=env, timeout=30, cwd=cwd)
                state = json.loads(state_path.read_text())
                return result, [c for c in state['calls'] if c[:2] == ['POST', 'repos/owner/repo/issues']], state

            # A body the parser accepts is filed, from any directory of the checkout.
            result, created, _ = file(VALID, checked / 'docs')
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(len(created), 1)
            self.assertTrue(created[0][2]['body'].startswith(VALID))
            # The yaml under "## Acceptance criteria" alone is refused with the parser's own words,
            # before any GitHub call.
            result, created, state = file(CRITERIA_ONLY, checked)
            self.assertEqual(result.returncode, 1, result.stdout)
            self.assertIn('Expected exactly one ## Acceptance section with one fenced yaml block.', result.stderr)
            self.assertIn('- acceptance must contain at least one criterion', result.stderr)
            self.assertIn('refused, nothing filed', result.stderr)
            self.assertEqual(state['calls'], [])
            # A repository that declares no parser files the same body as before.
            result, created, _ = file(CRITERIA_ONLY, plain)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(len(created), 1)
            self.assertTrue(created[0][2]['body'].startswith(CRITERIA_ONLY))

    def test_supplier_repository_files_nothing(self):
        # ADR-014: the supplier repository accepts no automatically filed issues. The install's
        # repository is the supplier when the pinned anwisa clone (or the task checkout) names it.
        render = module('child_supplier_render', REPO / 'scripts/anwisa/mac/render.py')
        with tempfile.TemporaryDirectory(prefix='queue-child-supplier-') as scratch:
            scratch = Path(scratch)
            tools = scratch / 'tools'; tools.mkdir()
            gh = tools / 'gh'; gh.write_text(GH); gh.chmod(0o755)
            state_path = scratch / 'state.json'
            body = scratch / 'body.md'; body.write_text('Unmet criterion and exact resume action.')
            install = scratch / 'install'
            render.render(install, repo='owner/repo', directory=str(install), name='anwisa', slots=1,
                          written_labels='anwisa', trusted_authors=['owner-login'], reviewer_login='owner-login')
            plain = scratch / 'plain'; plain.mkdir()
            subprocess.run(['git', 'init', '-q', str(plain)], check=True)
            env = dict(os.environ, PATH=str(tools)+os.pathsep+os.environ['PATH'], CHILD_FIXTURE=str(state_path))

            def manifest(base, supplier):
                (base / '.anwisa').mkdir(parents=True, exist_ok=True)
                (base / '.anwisa/factory.json').write_text(json.dumps({'anwisaRepo': supplier}))

            def file():
                state_path.write_text(json.dumps(dict(issues=[dict(number=7, id=700, state='open',
                    labels=[{'name': 'anwisa:active'}], milestone=dict(number=13, title='Stage', state='open'))],
                    calls=[], edges={})))
                result = subprocess.run([sys.executable, '-B', str(install / 'queue-child.py'), '--parent', '7',
                                         '--kind', 'remainder', '--title', 'Child work', '--body-file', str(body)],
                                        capture_output=True, text=True, env=env, timeout=30, cwd=plain)
                return result, json.loads(state_path.read_text())['calls']

            # The pinned clone names the install's repository: refused before any GitHub call.
            manifest(install / 'anwisa', 'Owner/Repo')
            result, calls = file()
            self.assertEqual(result.returncode, 1, result.stdout)
            self.assertIn('refused, nothing filed: owner/repo accepts no automatically filed issues', result.stderr)
            self.assertIn('ADR-014', result.stderr)
            self.assertEqual(calls, [])
            # A consumer install: the supplier is another repository, so the child is filed as before.
            manifest(install / 'anwisa', 'supplier-owner/supplier')
            result, calls = file()
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(len([c for c in calls if c[:2] == ['POST', 'repos/owner/repo/issues']]), 1)
            # No pinned clone: the task checkout's own manifest decides.
            (install / 'anwisa/.anwisa/factory.json').unlink()
            manifest(plain, 'owner/repo')
            result, calls = file()
            self.assertEqual(result.returncode, 1, result.stdout)
            self.assertEqual(calls, [])

    def test_normal_update_delivers_to_three_install_profiles(self):
        sys.argv.insert(1, str(REPO))
        fixture = module('autonomy_update', Path(__file__).with_name('test_install_update.py'))
        for name in ['anwisa', 'golden', 'readability']:
            # The installed release is this tree's template, committed in the fixture's own
            # supplier; the candidate is this tree again with a new Sortie build.
            class ProfileUpdate(fixture.InstallUpdateFixture):
                def render(self, *args, **kwargs):
                    original = subprocess.run
                    def profile(command, **options):
                        if '--name' in command and str(command[2]).endswith('/render.py'):
                            command = list(command)
                            command[command.index('--name')+1] = name
                        return original(command, **options)
                    with mock.patch.object(subprocess, 'run', profile):
                        return super().render(*args, **kwargs)

                def runTest(self):
                    self.candidate()
                    target, version = fixture.InstallUpdate.binary_target(self)
                    self.assertIn(target[:7]+' installed; backup ', self.update())
                    self.assertEqual(self.head(), target)
                    self.assertEqual(self.receipt()['anwisa_pin'], target)
                    self.assertTrue((self.install / 'queue-child.py').is_file())
                    self.assertTrue((self.install / 'sortie-blocker-resume.patch').is_file())
                    self.assertEqual(self.drift(), fixture.NO_DRIFT)
                    self.assertEqual(subprocess.check_output([str(self.install / 'bin/sortie'), '--version'],
                                                             text=True).strip(), 'sortie '+version)
            result = unittest.TestResult()
            ProfileUpdate().run(result)
            self.assertEqual(result.errors + result.failures, [], name+': '+str(result.errors + result.failures))


if __name__ == '__main__':
    unittest.main()
