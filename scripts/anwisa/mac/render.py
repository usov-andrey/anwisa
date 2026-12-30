#!/usr/bin/env python3
"""Render an install into an empty directory; never update a running install."""
import argparse
import json
import os
from pathlib import Path
import re
import runpy
import shlex
import subprocess
import tempfile
import unicodedata
import warnings
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

TEMPLATE = Path(__file__).resolve().parent
REPOSITORY_INPUTS = runpy.run_path(str(TEMPLATE / 'repository_inputs.py'))
# A consumer's host-side profile: a directory with this manifest (README "Profiles").
PROFILE_MANIFEST = 'anwisa-profile.json'
# Text hook points: a @HOOK_<POINT>@ line in the generic file the profile fragments replace.
TEXT_HOOKS = {'setup_admission': 'hooks/before_run.sh', 'watchdog': 'watchdog.sh',
              'watchdog_extra': 'watchdog-extra.sh', 'status_lines': 'check-extra.sh',
              'status_lines_late': 'check-extra.sh', 'report_producers': 'runs-sync.sh',
              'prompt_workflow': 'WORKFLOW.md',
              'prompt_review': 'prompts/review.md', 'prompt_decide': 'prompts/decide.md',
              'prompt_triage': 'hooks/reaction-triage.sh'}
# Data hook points: JSON the render checks and merges into one placeholder of a generic file.
DATA_HOOKS = {'transcript_calls': 'transcripts.py', 'trust_counts': 'trust-report.py',
              'session_commands': 'session-status.py'}
HOOK_POINTS = (*TEXT_HOOKS, 'focus_patterns', 'mcp_config', *DATA_HOOKS)
# The interpreter the install runs transcripts.py and session-status.py with (check-extra.sh, profile reports).
INSTALL_PYTHON = '/usr/bin/python3'
# Fields of a transcripts.py run record; a counted call kind may not take one.
RECORD_FIELDS = ('start', 'end', 'finished', 'tools', 'calls', 'session', 'workspace', 'agent', 'role',
                 'install', 'issue')
# Prompt hook points whose @HOOK_<POINT>@ line sits inside an expanding shell here-document: the text
# becomes the single-quoted shell variable named here, set at @HOOK_<POINT>_VALUE@ before the document.
HEREDOC_PROMPTS = {'prompt_triage': 'profile_prompt_triage'}
# Names the render writes itself; no profile file may take them.
RESERVED = (PROFILE_MANIFEST, 'render-inputs.json', 'app.json', 'reviewer-app.json')
# Paths onboard.ps1 adds to the install after the render: the target and anwisa clones, and the binary.
ONBOARDED_DIRECTORIES = ('repo', 'anwisa')
ONBOARDED_FILES = ('bin/sortie',)
# agents.json names each agent; Sortie runs it under this adapter kind.
AGENT_KINDS = {'codex': 'codex', 'claude-code': 'claude-code', 'antigravity': 'agent-client-protocol'}
# Sortie launches agent.command only for the default kind; a kind a rule selects starts its own default
# command, and agent-client-protocol has none. So an install with Antigravity makes that kind the default.
ANTIGRAVITY_AGENT = ('  kind: agent-client-protocol\n'
                     '  command: ["agy", "acp", "--dangerously-skip-permissions"]\n')
PROCESS_STOP_RULE = ('Process stop rule. Never use `pkill`, `killall`, or pattern-based `kill` or '
                     '`Stop-Process`, including PIDs from `pgrep` or `Get-Process`. To stop your own hung '
                     'test run, signal only a process you started by the PID you recorded at launch '
                     '(`$!` or a PID file), or signal a process group you created by its recorded PGID.')


def render_text(text, values, sections=None, hooks=None):
    """Keep @IF_<NAME>@ ... @END_<NAME>@ lines only when that switch is on.

    A line holding only @HOOK_<POINT>@ is replaced by that hook point's profile text, or dropped
    when no profile attaches to it; the profile text was rendered already and is not substituted again.
    """
    switches = sections or {}
    hooks = hooks or {}
    lines = []
    inside = None

    def substitute(match):
        if match.group() not in values:
            raise ValueError('Unknown placeholder ' + match.group())
        return values[match.group()]

    for line in text.splitlines(keepends=True):
        marker = re.fullmatch(r'@(IF|END)_([A-Z_]+)@', line.strip())
        if marker and marker[2] not in switches:
            raise ValueError('Unknown section ' + marker[2])
        if marker and marker[1] == 'IF':
            if inside:
                raise ValueError('Nested ' + marker[2].lower() + ' section')
            inside = marker[2]
        elif marker:
            if inside != marker[2]:
                raise ValueError('Unmatched ' + marker[2].lower() + ' section')
            inside = None
        elif not inside or switches[inside]:
            hook = re.fullmatch(r'@HOOK_([A-Z_]+)@', line.strip())
            if hook and hook[1].lower() in hooks:
                lines.append(hooks[hook[1].lower()])
            else:
                # One pass: a value cannot introduce a second placeholder substitution.
                lines.append(re.sub(r'@[A-Z_]+@', substitute, line))
    if inside:
        raise ValueError('Unclosed ' + inside.lower() + ' section')
    return ''.join(lines)


def agent_settings(settings, rule, mcp_config=None):
    selection = settings['rules'][rule]
    kind = selection['agent']
    if kind not in AGENT_KINDS:
        raise ValueError('unsupported agent for ' + rule)
    if 'model' not in selection and kind not in settings['models']:
        # A receipt written before the template knew this agent.
        raise ValueError('agents.models has no ' + kind + ' model for ' + rule)
    config = {'model': selection.get('model', settings['models'].get(kind)),
              'effort': selection.get('effort', settings['effort'])}
    if not all(isinstance(value, str) and value for value in config.values()):
        raise ValueError('model and effort must be nonempty strings')
    if kind == 'claude-code':
        config['permission_mode'] = 'bypassPermissions'
        if mcp_config:
            config['mcp_config'] = mcp_config
        if settings.get('fallback_model'):
            config['fallback_model'] = settings['fallback_model']
    if kind == 'antigravity':
        # agy already runs unattended; this answers a request it still sends.
        config['permissions'] = 'approve-all'
        if mcp_config:
            config['mcp_config'] = mcp_config
    kind = AGENT_KINDS[kind]
    return '      agent: ' + kind + '\n      ' + kind + ': ' + json.dumps(config)


def with_antigravity(workflow, settings):
    """Make Antigravity the workflow's default kind, in place of Codex, when an enabled rule selects it."""
    agents = {selection['agent'] for rule, selection in settings['rules'].items()
              if rule != 'audit' or settings['audit_enabled']}
    if 'antigravity' not in agents:
        return workflow
    if 'codex' in agents:
        # Codex would start without agent.command, which turns its desktop-control plugins off.
        raise ValueError('antigravity and codex cannot serve one install: Sortie launches only one agent.command')
    head, start, rest = workflow.partition('\nagent:\n')
    _, limits, rest = rest.partition('  max_concurrent_agents: ')
    rest, codex, after = rest.partition('\ncodex:\n')
    _, end, after = after.partition('\n\n')
    if not all((start, limits, codex, end)):
        raise ValueError('WORKFLOW.md has no Codex command and settings to replace')
    return head + start + ANTIGRAVITY_AGENT + limits + rest + '\n' + after


def absolute_path(value, option):
    if not value or not Path(value).is_absolute() or '..' in Path(value).parts or any(c in value for c in '\n\r\x00'):
        raise ValueError(option + ' must be an absolute path without parent traversal or control characters')
    return value


def profile_locations(profile_dirs):
    """Check external profile paths before loading their manifests."""
    if profile_dirs is None:
        return []
    if not isinstance(profile_dirs, list) or any(not isinstance(value, str) for value in profile_dirs):
        raise ValueError('profile_dirs must be a list of directories')
    checked = []
    for value in profile_dirs:
        path = Path(absolute_path(value, '--profile-dir'))
        if template_part(path) is not None:
            raise ValueError('--profile-dir must be outside the template: ' + value)
        checked.append(path.as_posix())
    if len(set(checked)) != len(checked):
        raise ValueError('profile-dir is given twice')
    return checked


def same_file(first, second):
    try:
        return os.path.samefile(first, second)
    except OSError:
        return False


def template_part(path):
    """The part of path below the template when path is in it, else None.

    Compared by filesystem identity: a case-insensitive volume reaches the template under other spellings too.
    """
    path = path.resolve()
    for ancestor in (path, *path.parents):
        if same_file(ancestor, TEMPLATE):
            return path.relative_to(ancestor)
    return None


def profile_file(root, relative, label):
    if (not isinstance(relative, str) or not relative or Path(relative).as_posix() != relative or
            Path(relative).is_absolute() or '..' in Path(relative).parts or any(c in relative for c in '\n\r\x00\\')):
        raise ValueError(label + ' must name a normalized relative file path inside the profile: ' + repr(relative))
    path = root / relative
    if path.is_symlink() or not path.is_file():
        raise ValueError(label + ' names a missing file: ' + relative)
    # A linked directory on the way may lead out of the profile.
    if not path.resolve().is_relative_to(root.resolve()):
        raise ValueError(label + ' resolves outside the profile: ' + relative)
    return path


def load_profiles(locations):
    """Read each profile manifest; every named file must exist and every hook point must be known."""
    profiles = []
    for location in locations:
        root = Path(location)
        if not (root / PROFILE_MANIFEST).is_file():
            raise ValueError('profile-dir has no ' + PROFILE_MANIFEST + ': ' + location)
        manifest = json.loads(profile_file(root, PROFILE_MANIFEST, location).read_text(encoding='utf-8'))
        if not isinstance(manifest, dict) or set(manifest) - {'files', 'hooks'}:
            raise ValueError(location + ': ' + PROFILE_MANIFEST + ' holds only files and hooks')
        files, hooks = manifest.get('files', []), manifest.get('hooks', {})
        if not isinstance(files, list) or len(set(map(str, files))) != len(files) or not isinstance(hooks, dict):
            raise ValueError(location + ': files must be a list of distinct paths and hooks an object')
        installed = {}
        for relative in files:
            source = profile_file(root, relative, location + ' file')
            if install_key(relative) in map(install_key, RESERVED):
                raise ValueError(location + ': ' + relative + ' is a reserved install name')
            installed[Path(relative)] = source
        attached = {}
        for point, entries in hooks.items():
            if point not in HOOK_POINTS:
                raise ValueError(location + ': unknown hook point ' + str(point))
            if not isinstance(entries, list) or not entries:
                raise ValueError(location + ': hook point ' + point + ' needs a list of files')
            attached[point] = [(relative, profile_file(root, relative, location + ' hook ' + point))
                               for relative in entries]
            if point == 'mcp_config' and any(Path(relative) not in installed for relative, _ in attached[point]):
                raise ValueError(location + ': mcp_config must name an installed file')
        profiles.append(dict(location=location, files=installed, hooks=attached))
    return profiles


def focus_patterns(sources):
    """Merge the profiles' focus patterns: the app, its name patterns an agent must not re-activate, and why."""
    merged = {'apps': [], 'open_apps': [], 'reasons': []}
    for source in sources:
        data = json.loads(source.read_text(encoding='utf-8'))
        if (not isinstance(data, dict) or set(data) != {'app', 'open_apps', 'reason'} or
                not isinstance(data['open_apps'], list) or not data['open_apps'] or
                any(not isinstance(data[key], str) or not data[key].strip() for key in ('app', 'reason'))):
            raise ValueError(source.name + ': focus patterns need app, open_apps and reason')
        if any(not isinstance(pattern, str) or not pattern or any(c in pattern for c in '\n;&|')
               for pattern in data['open_apps']):
            raise ValueError(source.name + ': invalid focus pattern')
        merged['apps'].append(data['app'])
        merged['open_apps'] += data['open_apps']
        merged['reasons'].append(data['reason'])
    return merged


def checked_pattern(pattern, label):
    """A one-line regular expression the render's Python compiles without a warning; INSTALL_PYTHON checks it too."""
    if not isinstance(pattern, str) or not pattern or '\n' in pattern:
        raise ValueError(label + ' needs a one-line regular expression')
    try:
        with warnings.catch_warnings():
            warnings.simplefilter('error')
            re.compile(pattern)
    except (re.error, Warning) as error:
        raise ValueError(label + ' has an invalid pattern: ' + str(error)) from None
    return pattern


def checked_patterns_runtime(patterns, label):
    """Compile the patterns once with INSTALL_PYTHON, which runs transcripts.py and session-status.py."""
    if not patterns:
        return patterns
    try:
        proc = subprocess.run([INSTALL_PYTHON, '-I', '-W', 'error', '-c',
                               'import json, re, sys\nfor p in json.load(sys.stdin): re.compile(p)'],
                              capture_output=True, text=True, input=json.dumps(patterns), timeout=30)
    except OSError as error:
        raise ValueError(INSTALL_PYTHON + ' cannot check the ' + label + ' patterns: ' + str(error)) from None
    if proc.returncode != 0 or proc.stderr:
        raise ValueError(label + ' has a pattern ' + INSTALL_PYTHON + ' rejects: ' +
                         (proc.stderr.strip().splitlines() or ['exit ' + str(proc.returncode)])[-1])
    return patterns


def report_text(value, label):
    """Text a report prints in one Markdown table cell or code span."""
    if not isinstance(value, str) or not value.strip() or any(c in value for c in '\n\r\x00|`'):
        raise ValueError(label + ' must be a nonempty one-line text without | or `')
    return value


def transcript_calls(sources):
    """Merge the tool calls transcripts.py counts: code-carrying tool names, command patterns in their
    code, and tool calls with fixed arguments. Each counted call is a kind and a canonical command."""
    merged = {'tools': [], 'commands': [], 'tool_calls': []}
    for source in sources:
        data = json.loads(source.read_text(encoding='utf-8'))
        label = source.name
        if not isinstance(data, dict) or not data or set(data) - set(merged) or any(
                not isinstance(value, list) for value in data.values()):
            raise ValueError(label + ': transcript calls hold lists tools, commands and tool_calls')
        for tool in data.get('tools', []):
            if not isinstance(tool, str) or not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', tool):
                raise ValueError(label + ': a tool must be an identifier')
            merged['tools'].append(tool)
        for entry, fields in [(entry, {'kind', 'pattern', 'command'}) for entry in data.get('commands', [])] + \
                [(entry, {'kind', 'tool', 'arguments', 'command'}) for entry in data.get('tool_calls', [])]:
            if not isinstance(entry, dict) or set(entry) != fields:
                raise ValueError(label + ': a counted call needs exactly ' + ', '.join(sorted(fields)))
            if (not isinstance(entry['kind'], str) or not re.fullmatch(r'[a-z][a-z0-9_]*', entry['kind']) or
                    entry['kind'] in RECORD_FIELDS):
                raise ValueError(label + ': a call kind must be a lower-case name other than ' + ', '.join(RECORD_FIELDS))
            report_text(entry['command'], label + ' command')
            if 'pattern' in entry:
                checked_pattern(entry['pattern'], label + ' command ' + entry['command'])
                merged['commands'].append(entry)
                continue
            if not isinstance(entry['tool'], str) or not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', entry['tool']):
                raise ValueError(label + ': a tool must be an identifier')
            if (not isinstance(entry['arguments'], dict) or not entry['arguments'] or any(
                    not isinstance(value, (bool, int, str)) for value in entry['arguments'].values())):
                raise ValueError(label + ': tool call arguments must be a nonempty object of plain values')
            merged['tool_calls'].append(entry)
    return merged


def trust_counts(sources):
    """The trust report's per-merged-PR counts: each reads one JSON-lines event file of the install."""
    counts = []
    for source in sources:
        data = json.loads(source.read_text(encoding='utf-8'))
        if not isinstance(data, dict) or set(data) != {'label', 'unit', 'events', 'limit'}:
            raise ValueError(source.name + ': a trust count needs exactly label, unit, events and limit')
        report_text(data['label'], source.name + ' label')
        report_text(data['unit'], source.name + ' unit')
        events = data['events']
        if (not isinstance(events, str) or not re.fullmatch(r'[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*', events) or
                {'.', '..'} & set(events.split('/'))):
            raise ValueError(source.name + ': events must be an install-relative file path')
        if type(data['limit']) is not int or data['limit'] < 0:
            raise ValueError(source.name + ': limit must be a whole number')
        counts.append(data)
    return counts


def session_commands(sources):
    """Process names session-status.py counts as a running command, besides the generic ones."""
    processes = []
    for source in sources:
        data = json.loads(source.read_text(encoding='utf-8'))
        if (not isinstance(data, dict) or set(data) != {'processes'} or not isinstance(data['processes'], list) or
                not data['processes']):
            raise ValueError(source.name + ': session commands need a nonempty processes list')
        processes += [checked_pattern(pattern, source.name + ' process') for pattern in data['processes']]
    return processes


def checked_focus_guard(text):
    """Run the rendered guard's module code once: a pattern that breaks it at run time fails the render."""
    try:
        with warnings.catch_warnings():
            # /usr/bin/python3 runs the guard; a newer Python rejects what it only warns about.
            warnings.simplefilter('error')
            exec(compile(text, 'focus-guard.py', 'exec'), {'__name__': 'focus_guard_check'})
    except (SyntaxError, re.error, Warning, ValueError, TypeError, KeyError) as error:
        raise ValueError('focus_patterns break focus-guard.py: ' + str(error)) from None
    return text


def install_key(relative):
    """How APFS compares install paths: case-insensitive and normalization-insensitive."""
    return unicodedata.normalize('NFD', unicodedata.normalize('NFD', Path(relative).as_posix()).casefold())


def checked_focus_guard_runtime(text, settings_text):
    """Run the rendered guard once with the interpreter its PreToolUse hook names in claude-settings.json."""
    hooks = [hook['command'] for entry in json.loads(settings_text)['hooks']['PreToolUse'] for hook in entry['hooks']
             if hook['command'].endswith('/focus-guard.py')]
    if len(hooks) != 1:
        raise ValueError('claude-settings.json must run focus-guard.py once')
    interpreter = shlex.split(hooks[0])[:-1]
    with tempfile.TemporaryDirectory(prefix='anwisa-guard-') as scratch:
        guard = Path(scratch) / 'focus-guard.py'
        guard.write_text(text, encoding='utf-8')
        try:
            proc = subprocess.run([*interpreter, '-W', 'error', str(guard)], capture_output=True, text=True,
                                  input=json.dumps({'tool_input': {'command': 'open -a Example'}}), timeout=30)
        except OSError as error:
            raise ValueError('hook interpreter ' + interpreter[0] + ' cannot run focus-guard.py: ' + str(error)) from None
    if proc.returncode != 0 or proc.stderr:
        raise ValueError('focus_patterns break focus-guard.py under ' + interpreter[0] + ': ' +
                         (proc.stderr.strip().splitlines() or ['exit ' + str(proc.returncode)])[-1])
    return text


def fragment_text(source):
    """A hook fragment's text; its leading shellcheck directive serves only the source lint."""
    text = source.read_text(encoding='utf-8')
    text = re.sub(r'\A# shellcheck [^\n]*\n', '', text)
    return text if not text or text.endswith('\n') else text + '\n'


def checked_runs_sources(sources, name, repo):
    """Other installs whose runs this install's runs-sync.sh publishes in one table."""
    checked = []
    for source in sources or []:
        if not isinstance(source, dict) or set(source) != {'name', 'directory', 'repo'}:
            raise ValueError('runs source needs exactly name, directory and repo')
        if (not isinstance(source['name'], str) or not re.fullmatch(r'[A-Za-z0-9_-]+', source['name']) or
                not isinstance(source['repo'], str) or
                not re.fullmatch(r'[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+', source['repo']) or
                not isinstance(source['directory'], str) or
                not re.fullmatch(r'/[A-Za-z0-9_./-]+', source['directory']) or
                '..' in Path(source['directory']).parts):
            raise ValueError('runs source needs a simple name, owner/name repo and absolute directory')
        checked.append(dict(name=source['name'], directory=source['directory'], repo=source['repo']))
    names = [name] + [source['name'] for source in checked]
    repos = [repo] + [source['repo'] for source in checked]
    if len(set(names)) != len(names) or len(set(repos)) != len(repos):
        raise ValueError('runs sources need one install per name and repository')
    return checked


def implementer_app(path, repo):
    """Non-secret identity of the implementer GitHub App; the key stays at key_path."""
    if not path:
        return None
    app = json.loads(Path(path).read_text(encoding='utf-8'))
    if not isinstance(app, dict) or set(app) != {'slug', 'app_id', 'installation_id', 'bot_user_id', 'key_path'}:
        raise ValueError('app-file needs exactly slug, app_id, installation_id, bot_user_id, key_path')
    if not isinstance(app['slug'], str) or not re.fullmatch(r'[a-z0-9][a-z0-9-]*', app['slug']):
        raise ValueError('app slug must be lowercase letters, digits and dashes')
    for key in ('app_id', 'installation_id', 'bot_user_id'):
        if not isinstance(app[key], int) or isinstance(app[key], bool) or app[key] < 1:
            raise ValueError('app ' + key + ' must be a positive integer')
    absolute_path(app['key_path'], 'app key_path')
    return dict(app, repository=repo)


def checked_owner_inputs(reviewer_login, time_zone, process_cost_repo):
    """Owner-specific values the scripts read from render-inputs.json at run time."""
    if reviewer_login is not None and (not isinstance(reviewer_login, str) or
                                       not re.fullmatch(r'[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})(?:\[bot\])?', reviewer_login)):
        raise ValueError('reviewer-login must be a GitHub login')
    if time_zone is not None:
        if not isinstance(time_zone, str) or not (
                re.fullmatch(r'UTC|[+-](?:0\d|1[0-4]):[0-5]\d', time_zone) or
                re.fullmatch(r'[A-Za-z_]+(?:/[A-Za-z0-9_+-]+){1,2}', time_zone)):
            raise ValueError('time-zone must be UTC, an offset such as +07:00, or an IANA name such as Asia/Bangkok')
        if '/' in time_zone:
            # runs-report.py resolves the zone at import; an unknown name would break the install.
            try:
                ZoneInfo(time_zone)
            except (ZoneInfoNotFoundError, ValueError, OSError):
                raise ValueError(f'time-zone {time_zone} is not a known IANA zone') from None
    if process_cost_repo is not None and (not isinstance(process_cost_repo, str) or
                                          not re.fullmatch(r'[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+', process_cost_repo)):
        raise ValueError('process-cost-repo must be owner/name')
    return {key: value for key, value in (('reviewer_login', reviewer_login), ('time_zone', time_zone),
                                          ('process_cost_repo', process_cost_repo)) if value is not None}


def checked_form_checks(form_checks):
    """Check contexts that judge only the PR form; review-ready.py returns a PR red only on them."""
    if form_checks is None:
        return None
    if (not isinstance(form_checks, list) or len(set(form_checks)) != len(form_checks) or
            any(not isinstance(name, str) or not re.fullmatch(r'[A-Za-z0-9_.()-]+(?: [A-Za-z0-9_.()-]+)*', name)
                for name in form_checks)):
        raise ValueError('form-checks must be distinct check names')
    if 'verify' in form_checks:
        raise ValueError('form-checks must not name verify: a red verify goes to the review')
    return form_checks


def label_values(written_labels):
    """Writers use the selected label set; every reader also accepts the other name."""
    if written_labels not in (None, 'legacy', 'anwisa'):
        raise ValueError('written-labels must be legacy or anwisa')
    selected = written_labels or 'legacy'
    other = 'anwisa' if selected == 'legacy' else 'legacy'
    pairs = {entry['role']: entry for entry in
             json.loads((TEMPLATE / 'label-names.json').read_text(encoding='utf-8'))['labels']}
    values = {}
    for role in ('active', 'handoff', 'done', 'stuck'):
        values['@' + role.upper() + '_LABEL@'] = pairs[role][selected]
        values['@' + role.upper() + '_LABEL_ALT@'] = pairs[role][other]
    return values


def without_auto_merge(workflow):
    """Approved PRs wait for a person; merge_completion still finishes the issue after their merge."""
    before, start, rest = workflow.partition('\n  auto_merge:\n')
    _, end, after = rest.partition('\n  merge_completion:\n')
    if not start or not end or workflow.count(start) != 1:
        raise ValueError('WORKFLOW.md has no single auto_merge reaction to leave out')
    return before + end + after.replace('session.stopped, auto_merge.merged, budget.held', 'session.stopped, budget.held')


def render(output, repo, directory, name, slots, agents_file=None, anwisa_pin=None,
           runs_sources=None, reviewer_login=None, time_zone=None, process_cost_repo=None,
           trusted_authors=None, app_file=None, reviewer_app_file=None, written_labels=None,
           form_checks=None, admission=None, process_milestone=None, ci_ops=None, anwisa_repo=None,
           profile_dirs=None, additional_directories=None, repository_inputs=None, merge=None, *, games=None, **retired_inputs):
    # Installed updaters from older pins call render() with the old receipt as kwargs.
    # The legacy switch identifies that format; profile-owned settings are consumed by
    # the external profile. New receipts still reject unrecognized inputs.
    if (games is not None and type(games) is not bool) or (games is None and retired_inputs):
        raise ValueError('invalid render inputs: ' + ', '.join(sorted(retired_inputs or {'games'})))
    if games and not profile_dirs:
        raise ValueError('This legacy receipt requires an external profile. Supply --profile-dir (profile_dirs in the receipt).')
    if additional_directories is None:
        additional_directories = []
    if not isinstance(additional_directories, list) or any(not isinstance(path, str) for path in additional_directories):
        raise ValueError('additional_directories must be a list of absolute paths')
    for path in additional_directories:
        absolute_path(path, '--additional-directory')
    # Old updaters pass this retired receipt field directly to the target renderer.
    # Accept it without reading its path or carrying it into the new receipt.
    if process_milestone is not None and (type(process_milestone) is not int or process_milestone < 1):
        raise ValueError('process_milestone must be a positive milestone number')
    # The only accounts whose PR/issue text may reach a session; no built-in account stands in.
    if trusted_authors is None:
        raise ValueError('trusted_authors is required: pass --trusted-author for each owner and reviewer login')
    if (not isinstance(trusted_authors, list) or not trusted_authors or
            any(not isinstance(login, str) or not re.fullmatch(r'[A-Za-z0-9_-]+(?:\[bot\])?', login)
                for login in trusted_authors)):
        raise ValueError('trusted_authors must be a nonempty list of GitHub logins')
    if anwisa_pin is None:
        anwisa_pin = subprocess.check_output(['git', '-C', str(TEMPLATE), 'rev-parse', 'HEAD'],
                                            text=True, stderr=subprocess.DEVNULL).strip()
    if not re.fullmatch(r'[0-9a-f]{40}', anwisa_pin):
        raise ValueError('anwisa-pin must be a full commit SHA')
    if not re.fullmatch(r'[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+', repo):
        raise ValueError('repo must be owner/name')
    if not re.fullmatch(r'/[A-Za-z0-9_./-]+', directory) or '..' in Path(directory).parts:
        raise ValueError('dir must be an absolute path without spaces or shell metacharacters')
    if not re.fullmatch(r'[A-Za-z0-9_-]+', name) or slots < 1:
        raise ValueError('name must be a simple identifier and slots must be positive (0 is unlimited)')
    locations = profile_locations(profile_dirs)
    host_profiles = load_profiles(locations)
    mcp_files = [relative for profile in host_profiles for relative, _ in profile['hooks'].get('mcp_config', [])]
    if len(mcp_files) > 1:
        raise ValueError('only one profile file may be the MCP config')
    sources = checked_runs_sources(runs_sources, name, repo)
    app = implementer_app(app_file, repo)
    reviewer_app = implementer_app(reviewer_app_file, repo)
    repository_directory = REPOSITORY_INPUTS['input_directory'](repository_inputs)
    profile = REPOSITORY_INPUTS['render_profile'](repository_directory, repo)
    if profile.get('pairedCutover') and not reviewer_app:
        raise ValueError('paired reviewer migration requires --reviewer-app-file; hold the update until the paired protection cutover')
    if reviewer_app:
        if app and (reviewer_app['app_id'] == app['app_id'] or reviewer_app['slug'] == app['slug']):
            raise ValueError('reviewer and implementer must be separate GitHub Apps')
        app_login = reviewer_app['slug'] + '[bot]'
        if reviewer_login and reviewer_login != app_login:
            raise ValueError('reviewer-login must match reviewer App')
        reviewer_login = app_login
        trusted_authors = list(dict.fromkeys([*trusted_authors, app_login]))
    elif not reviewer_login:
        raise ValueError('reviewer-login is required without --reviewer-app-file: the account review prompts pass to gh-reviewer.ps1')
    if app:
        implementer_login = app['slug'] + '[bot]'
        trusted_authors = list(dict.fromkeys([*trusted_authors, implementer_login]))
    owner_inputs = checked_owner_inputs(reviewer_login, time_zone, process_cost_repo)
    if admission is None:
        admission = json.loads((TEMPLATE / 'admission.json').read_text(encoding='utf-8'))
    # Legacy mac15 receipts must migrate through the normal install updater.
    # Retired readiness inputs are discarded and never reach WORKFLOW or a new receipt.
    if isinstance(admission, dict):
        admission = {key: value for key, value in admission.items()
                     if key not in ('ready_labels', 'remainders')}
    if (not isinstance(admission, dict) or set(admission) - {'wip_limit', 'owner_login'} or
            not isinstance(admission.get('wip_limit'), int) or isinstance(admission['wip_limit'], bool) or admission['wip_limit'] < 1):
        raise ValueError('admission needs a positive wip_limit and optional owner_login')
    admission = dict(admission, owner_login=admission.get('owner_login', repo.split('/')[0]))
    if not isinstance(admission['owner_login'], str) or not re.fullmatch(r'[A-Za-z0-9_-]+', admission['owner_login']):
        raise ValueError('admission owner_login must be a GitHub login')
    if merge not in (None, 'auto', 'owner'):
        raise ValueError("merge must be 'auto' or 'owner'")
    labels = label_values(written_labels)
    form_checks = checked_form_checks(form_checks)
    settings = json.loads(Path(agents_file or TEMPLATE / 'agents.json').read_text(encoding='utf-8'))
    selections = {rule: agent_settings(settings, rule, directory + '/' + mcp_files[0] if mcp_files else None)
                  for rule in ('implement', 'review', 'decide', 'audit')}
    output = Path(output)
    if output.is_symlink() or (output.exists() and (not output.is_dir() or any(output.iterdir()))):
        raise ValueError('output must be a new or empty directory; live installs are never overwritten')
    if output.resolve() == TEMPLATE or TEMPLATE in output.resolve().parents:
        raise ValueError('output must be outside the template')
    # Every install uses the same queue namespace.
    values = {'@REPO@': repo, '@DIR@': directory, '@LABEL@': 'anwisa', '@NAME@': name,
              '@SLOTS@': str(slots),
              '@REVIEWER_ARGUMENT@': '' if reviewer_app else ' -ExpectedLogin ' + reviewer_login,
              '@TRUSTED_AUTHORS_JSON@': json.dumps(trusted_authors),
              '@RUNS_SOURCES@': ''.join(' "' + '='.join((source['name'], source['directory'], source['repo'])) + '"'
                                        for source in sources),
              '@ADDITIONAL_DIRECTORIES_JSON@': json.dumps(
                  [directory + '/anwisa', '/tmp', directory, *additional_directories]),
              '@REVIEW_MODEL@': settings['rules']['review'].get(
                  'model', settings['models'][settings['rules']['review']['agent']]),
              '@AGENT_INDEPENDENCE_WARNING@': (
                  "printf '%s\\n' 'warning: implement and review both use " +
                  settings['rules']['implement']['agent'] + "; independent sessions share an agent kind'"
                  if settings['rules']['implement']['agent'] == settings['rules']['review']['agent'] else '')}
    values['@ADMISSION_JSON@'] = json.dumps(dict(admission,
        active_label=labels['@ACTIVE_LABEL@'],
        parking_labels=[labels['@STUCK_LABEL@'], labels['@STUCK_LABEL_ALT@']],
        excluded_labels=[labels['@HANDOFF_LABEL@'], labels['@HANDOFF_LABEL_ALT@'],
                         labels['@DONE_LABEL@'], labels['@DONE_LABEL_ALT@'],
                         labels['@STUCK_LABEL@'], labels['@STUCK_LABEL_ALT@'], 'process-cost',
                         'needs-acceptance-spec'],
        decision_label='anwisa:decide', cross_cutting_label='anwisa:cross-cutting',
        main_red_labels=['main-red']))
    values.update(labels)
    values['@PROCESS_STOP_RULE@'] = PROCESS_STOP_RULE
    values.update({'@' + rule.upper() + '_SETTINGS@': text for rule, text in selections.items()})
    values['@AUDIT_RULE@'] = ('    - name: audit\n      match:\n        labels: ["anwisa:audit"]\n'
                            '      token_reserve: 200000\n      template: ./prompts/audit.md\n' + selections['audit'] + '\n'
                            if settings['audit_enabled'] else '')
    focus = [source for profile in host_profiles for _, source in profile['hooks'].get('focus_patterns', [])]
    # JSON escapes keep the value one raw Python string literal in focus-guard.py.
    values['@FOCUS_JSON@'] = json.dumps(focus_patterns(focus)).replace("'", '\\u0027')
    data = {point: check([source for profile in host_profiles for _, source in profile['hooks'].get(point, [])])
            for point, check in (('transcript_calls', transcript_calls), ('trust_counts', trust_counts),
                                 ('session_commands', session_commands))}
    checked_patterns_runtime([call['pattern'] for call in data['transcript_calls']['commands']], 'transcript_calls')
    checked_patterns_runtime(data['session_commands'], 'session_commands')
    for point, value in data.items():
        values['@' + point.upper() + '_JSON@'] = json.dumps(value).replace("'", '\\u0027')
    hooks = {point: ''.join(render_text(fragment_text(source), values)
                            for profile in host_profiles for _, source in profile['hooks'].get(point, []))
             for point in TEXT_HOOKS}
    for point, variable in HEREDOC_PROMPTS.items():
        # Profile prose is data, never shell source: no line of it can end the document, and the
        # document expands the variable once without reading $, ` or \ in its value.
        text = hooks[point]
        value = text[:-1] if text.endswith('\n') else text
        hooks[point + '_value'] = ('    ' + variable + "='" + value.replace("'", "'\\''") + "'\n") if text else ''
        hooks[point] = ('$' + variable + '\n') if text else ''
    rendered = []
    for source in sorted(TEMPLATE.rglob('*')):
        if not source.is_file() or '__pycache__' in source.parts:
            continue
        relative = source.relative_to(TEMPLATE)
        if relative.name in ('render.py', 'README.md', 'agents.json', 'admission.json'):
            continue
        text = render_text(source.read_text(encoding='utf-8'), values, hooks=hooks)
        if relative == Path('WORKFLOW.md') and merge == 'owner':
            text = without_auto_merge(text)
        if relative == Path('WORKFLOW.md'):
            text = with_antigravity(text, settings)
        if relative == Path('focus-guard.py'):
            text = checked_focus_guard(text)
            text = checked_focus_guard_runtime(text, render_text(
                (TEMPLATE / 'claude-settings.json').read_text(encoding='utf-8'), values))
        rendered.append((relative, text, source.suffix in ('.sh', '.py') or relative.name == 'anwisa-update' or
                         relative.parts[0] in ('app-bin', 'session-bin', 'agent-bin')))
    # Install paths compare as APFS does (install_key); the files the render writes itself are planned
    # too, and a file never stands where another needs a directory.
    installed = {install_key(relative): 'the template' for relative, _, _ in rendered}
    installed.update({install_key(name): 'the render' for name in RESERVED})
    installed.update({install_key(name): 'onboarding' for name in ONBOARDED_FILES})
    clones = set(map(install_key, ONBOARDED_DIRECTORIES))
    for profile in host_profiles:
        for relative, source in profile['files'].items():
            if install_key(relative) in installed:
                raise ValueError(profile['location'] + ': ' + relative.as_posix() + ' is already installed by ' +
                                 installed[install_key(relative)])
            for path in (relative, *relative.parents):
                if install_key(path) in clones:
                    raise ValueError(profile['location'] + ': ' + relative.as_posix() + ' is inside ' +
                                     path.as_posix() + '/, the clone onboarding creates')
            installed[install_key(relative)] = profile['location']
            rendered.append((relative, render_text(source.read_text(encoding='utf-8'), values),
                             relative.suffix in ('.sh', '.py')))
    for relative in [relative for relative, _, _ in rendered] + list(map(Path, ONBOARDED_FILES)):
        for parent in relative.parents:
            if install_key(parent) in installed:
                raise ValueError(installed[install_key(parent)] + ': ' + parent.as_posix() +
                                 ' is installed as a file, but ' + relative.as_posix() + ' needs it as a directory')
    # Parse and check every source first, so a bad template or profile leaves no partial install.
    output.mkdir(parents=True, exist_ok=True)
    for relative, text, executable in rendered:
        target = output / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding='utf-8')
        target.chmod(0o755 if executable else 0o644)
    # Only declared, non-secret render inputs; never copy environment or credential files.
    inputs = dict(repo=repo, directory=directory, name=name, slots=slots,
                  anwisa_pin=anwisa_pin, agents=settings, admission=admission,
                  repository_inputs=str(repository_directory))
    # Optional inputs stay out of receipts that do not use them, so older receipts still match.
    if process_milestone is not None:
        inputs['process_milestone'] = process_milestone
    if profile_dirs is not None:
        inputs['profile_dirs'] = locations
    if sources:
        inputs['runs_sources'] = sources
    if additional_directories:
        inputs['additional_directories'] = additional_directories
    if app:
        inputs['app'] = app
        (output / 'app.json').write_text(json.dumps(app, indent=2) + '\n', encoding='utf-8')
    if reviewer_app:
        inputs['reviewer_app'] = reviewer_app
        (output / 'reviewer-app.json').write_text(json.dumps(reviewer_app, indent=2) + '\n', encoding='utf-8')
    inputs.update(owner_inputs)
    inputs['trusted_authors'] = trusted_authors
    if written_labels is not None:
        inputs['written_labels'] = written_labels
    if form_checks is not None:
        inputs['form_checks'] = form_checks
    if merge is not None:
        inputs['merge'] = merge
    if anwisa_repo is not None:
        inputs['anwisa_repo'] = anwisa_repo
    (output / 'render-inputs.json').write_text(json.dumps(inputs, indent=2) + '\n', encoding='utf-8')
    return len(rendered)


def render_inputs(path, output):
    """Use the same receipt format as drift checks and install updates."""
    inputs = json.loads(Path(path).read_text(encoding='utf-8'))
    with tempfile.TemporaryDirectory(prefix='anwisa-inputs-') as scratch:
        args = dict(inputs)
        agents = args.pop('agents', None)
        if agents is not None:
            settings = Path(scratch) / 'agents.json'
            settings.write_text(json.dumps(agents), encoding='utf-8')
            args['agents_file'] = settings
        for key, argument in (('app', 'app_file'), ('reviewer_app', 'reviewer_app_file')):
            app = args.pop(key, None)
            if app is not None:
                app_file = Path(scratch) / (key + '.json')
                app_file.write_text(json.dumps({k: v for k, v in app.items() if k != 'repository'}),
                                    encoding='utf-8')
                args[argument] = app_file
        return render(output, **args)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--inputs', help='Non-secret render-inputs.json receipt; use with --output only')
    parser.add_argument('--output', required=True)
    for key in ('repo', 'dir', 'name'):
        parser.add_argument('--' + key)
    parser.add_argument('--slots', type=int)
    parser.add_argument('--process-milestone', type=int, help='Open process milestone number for pipeline-own issues')
    parser.add_argument('--admission-file', help='Install queue admission JSON: wip_limit, optional owner_login')
    parser.add_argument('--agents-file', help='Role settings JSON; defaults to the template agents.json')
    parser.add_argument('--anwisa-pin', help='Full role/script commit SHA; defaults to this checkout HEAD')
    parser.add_argument('--runs-source', action='append', default=[], metavar='NAME=DIR=OWNER/REPO',
                        help='Another install whose runs runs-sync.sh publishes in this table (repeatable)')
    parser.add_argument('--additional-directory', action='append', metavar='PATH',
                        help='Additional absolute directory Claude Code can access (repeatable)')
    parser.add_argument('--app-file', help='Implementer GitHub App JSON: slug, app_id, installation_id, '
                        'bot_user_id, key_path; without it Sortie runs on the plain gh token')
    parser.add_argument('--reviewer-app-file', help='Reviewer GitHub App JSON; same fields as --app-file')
    parser.add_argument('--repository-inputs', help='Directory holding reviewer-repositories.json and protection canons; '
                        'defaults to ANWISA_REPOSITORY_INPUTS')
    parser.add_argument('--reviewer-login', help='Reviewer account review prompts pass to gh-reviewer.ps1; required without --reviewer-app-file')
    parser.add_argument('--time-zone', help='Zone of the runs report times: UTC, +HH:MM or an IANA name (default: system zone)')
    parser.add_argument('--process-cost-repo', help='owner/name holding process-cost receipt issues (runs report)')
    parser.add_argument('--trusted-author', action='append', help='Trusted GitHub login (repeatable, required): the owner and reviewer accounts')
    parser.add_argument('--written-labels', choices=('legacy', 'anwisa'),
                        help='Label set Sortie writes (label-names.json); readers accept both. Default legacy')
    parser.add_argument('--form-check', action='append',
                        help='Check that judges only the PR form (repeatable); red only on these returns the PR without a review')
    parser.add_argument('--merge', choices=('auto', 'owner'),
                        help='Who merges an approved green PR: Sortie (default) or a person')
    parser.add_argument('--profile-dir', action='append', metavar='PATH',
                        help='External profile directory with ' + PROFILE_MANIFEST + ' (repeatable)')
    args = parser.parse_args()
    try:
        if args.inputs:
            if any(value for key, value in vars(args).items() if key not in ('inputs', 'output')):
                raise ValueError('--inputs accepts only --output alongside it; edit the receipt for other settings')
            count = render_inputs(args.inputs, args.output)
            print(f'Rendered {count} files: {args.output}')
            return
        if any(getattr(args, key) is None for key in ('repo', 'dir', 'name', 'slots')):
            raise ValueError('provide --inputs or all of --repo, --dir, --name, --slots')
        sources = []
        for value in args.runs_source:
            parts = value.split('=')
            if len(parts) != 3:
                raise ValueError('runs-source must be NAME=DIR=OWNER/REPO')
            sources.append(dict(zip(('name', 'directory', 'repo'), parts)))
        count = render(args.output, args.repo, args.dir, args.name, args.slots,
                       agents_file=args.agents_file, anwisa_pin=args.anwisa_pin, runs_sources=sources,
                       reviewer_login=args.reviewer_login, time_zone=args.time_zone,
                       process_cost_repo=args.process_cost_repo, trusted_authors=args.trusted_author,
                       app_file=args.app_file, reviewer_app_file=args.reviewer_app_file,
                       written_labels=args.written_labels, form_checks=args.form_check,
                       process_milestone=args.process_milestone, merge=args.merge, additional_directories=args.additional_directory,
                       repository_inputs=str(Path(args.repository_inputs).resolve()) if args.repository_inputs else None,
                       profile_dirs=None if args.profile_dir is None else
                       [str(Path(value).resolve()) if value else value
                        for value in args.profile_dir],
                       admission=json.loads(Path(args.admission_file).read_text(encoding='utf-8')) if args.admission_file else None)
    except (ValueError, OSError, KeyError, TypeError, subprocess.CalledProcessError) as error:
        parser.exit(2, str(error) + '\n')
    print(f'Rendered {count} files: {args.output} (slots={args.slots})')


if __name__ == '__main__':
    main()
