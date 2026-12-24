#!/usr/bin/env python3
"""Start pipeline PowerShell safely; retry only its pre-script assembly-parser abort."""
import os
from pathlib import Path
import subprocess
import sys
import time


def run(args, **kwargs):
    # Set before process creation: neither -NoProfile nor code in a .ps1 can
    # prevent multicore JIT profile playback before the script starts.
    env = dict(kwargs.pop('env', os.environ), DOTNET_MultiCoreJitMinNumCpus='ffffffff',
               COMPlus_MultiCoreJitMinNumCpus='ffffffff')
    for attempt in range(2):
        result = subprocess.run(args, env=env, capture_output=True, **kwargs)
        error = result.stderr.decode('utf-8', errors='replace') if isinstance(result.stderr, bytes) else result.stderr
        if (attempt or result.returncode not in (-6, 134) or
                'Unhandled exception. System.IO.FileLoadException' not in error or
                'The given assembly name was invalid' not in error or
                'System.Reflection.AssemblyNameParser.Parse' not in error):
            return result
        # Nothing in the requested script ran. Ordinary failures and post-start
        # errors must never replay a script that could already have posted a verdict.
        time.sleep(1)


def main():
    args = sys.argv[1:]
    options = {}
    if args[:1] == ['--timeout']:
        options['timeout'] = int(args[1])
        args = args[2:]
    if args[:1] == ['--reviewer']:
        # Source checkout: mac/ -> sortie/ -> scripts/. Rendered installs use the
        # controller-pinned clone, never an untrusted worktree's reviewer script.
        scripts = Path(__file__).resolve().parents[2]
        if not (scripts / 'gh-reviewer.ps1').is_file():
            scripts = Path(__file__).resolve().parent / 'anwisa/scripts'
        review_args = args[1:]
        repo_positions = [i for i, arg in enumerate(review_args) if arg.lower() == '-repo']
        if len(repo_positions) > 1 or (repo_positions and repo_positions[0] + 1 == len(review_args)):
            print('reviewer launcher requires exactly one -Repo', file=sys.stderr)
            return 2
        # Do not let a caller replace launcher-controlled identity/credential switches.
        import importlib.util
        spec = importlib.util.spec_from_file_location('reviewer_app', Path(__file__).with_name('reviewer-app.py'))
        reviewer = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(reviewer)
        try:
            directory = reviewer.input_directory()
            app_env = reviewer.environment(review_args[repo_positions[0] + 1] if repo_positions else '', directory)
        except reviewer.RepositoryInputError as error:
            print(error, file=sys.stderr)
            return 2
        except Exception as error:
            # Config and API errors can contain secrets; never forward exception text.
            print('reviewer App mint/configuration failed (' + type(error).__name__ +
                  '); check reviewer-app.json and the App installation', file=sys.stderr)
            return 2
        if app_env is not None:
            controlled = ('-tokenfromenv', '-tokenfromproxy', '-tokenfromapp', '-secretpath', '-expectedlogin')
            if any(arg.lower().split(':')[0] in controlled for arg in review_args):
                print('reviewer App identity is controlled by reviewer-app.json', file=sys.stderr)
                return 2
            review_args += ['-TokenFromApp']
        options['env'] = dict(os.environ if app_env is None else app_env, ANWISA_REPOSITORY_INPUTS=str(directory))
        args = ['-NoProfile', '-File', str(scripts / 'gh-reviewer.ps1'), *review_args]
    result = run(['pwsh', *args], **options)
    sys.stdout.buffer.write(result.stdout)
    sys.stderr.buffer.write(result.stderr)
    return 128 - result.returncode if result.returncode < 0 else result.returncode


if __name__ == '__main__':
    sys.exit(main())
