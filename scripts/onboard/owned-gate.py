#!/usr/bin/env python3
"""Check a consumer-owned anwisa-gates.yml against the language gate contract.

scripts/onboard.ps1 runs this before it moves the pin of a consumer that lists
.github/workflows/anwisa-gates.yml in ownedWorkflows. Two shapes pass:

- the generated hosted-runner-check job: a depth-two consumer checkout, anwisa@pin at
  anwisa-canon, the gate and its verdict. The pinned gate then runs the language baseline check;
- checkout-free gates: no job checks out a repository, and a hosted-runner-check job runs for
  every tree change and fails on a violation. Such a gate stages the files it judges and
  downloads the pinned files that checkout-free-files.json lists. The pinned gate does not run
  the language baseline check there, because that check reads a consumer checkout with its base.
"""
import argparse
from pathlib import Path
import sys

ONBOARD = Path(__file__).resolve().parent
sys.path.insert(0, str(ONBOARD.parent / 'lib'))
from workflow_yaml import MappingNode, SequenceNode, YAMLError, compose  # noqa: E402

CHECKOUT = 'actions/checkout'
CHECKOUT_FREE = (
    'owned-gate: .github/workflows/anwisa-gates.yml runs checkout-free gates. Its hosted-runner-check '
    'judges a tree it stages, so the pinned gate does not run the language baseline check, which reads a '
    'consumer checkout with its base. The pin update still installs the rule in AGENTS.md and the '
    'baseline; enforce it from the trusted gate with consumer-language.py check (scripts/onboard.md, '
    '"Checkout-free PR gates"). The pinned files each gate needs: scripts/onboard/checkout-free-files.json.'
)


def read_node(node):
    if isinstance(node, MappingNode):
        result = {}
        for key, value in node.value:
            if not isinstance(key.value, str) or key.value in result or key.value == '<<':
                raise ValueError('ambiguous workflow mapping')
            result[key.value] = read_node(value)
        return result
    if isinstance(node, SequenceNode):
        return [read_node(child) for child in node.value]
    return node.value


def read_workflow(path):
    return read_node(compose(path.read_text(encoding='utf-8-sig')))


def checks_out(job):
    # A reusable workflow may check out anything; only plain steps can prove there is none.
    if 'uses' in job:
        return True
    return any(isinstance(step.get('uses'), str) and step['uses'].split('@', 1)[0] == CHECKOUT
               for step in job.get('steps') or [])


def verify(root, supplier, pin):
    """Return 'generated' or 'checkout-free'; raise ValueError naming the contract otherwise."""
    try:
        workflow = read_workflow(root / '.github/workflows/anwisa-gates.yml')
        header = read_workflow(ONBOARD / 'gates-header.yml')
        template = read_workflow(ONBOARD / 'tree-gate-job.yml')['jobs']['__GATE_ID__']
        job = workflow['jobs']['hosted-runner-check']
        if workflow['on']['pull_request'] != header['on']['pull_request']:
            raise ValueError('pull_request trigger does not match the generated trigger')
        if job.get('if') != template['if'] or 'continue-on-error' in job:
            raise ValueError('hosted-runner-check must run for tree changes and fail on violations')
        if not any(checks_out(other) for other in workflow['jobs'].values()):
            if not job.get('steps'):
                raise ValueError('hosted-runner-check runs no step')
            return 'checkout-free'

        expected = {step['name']: step for step in template['steps']}
        names = ('checkout this repository', 'checkout anwisa@pin', 'hosted-runner-check', 'publish verdict')
        steps = [step for step in job['steps'] if step.get('name') in names]
        if tuple(step['name'] for step in steps) != names:
            raise ValueError('hosted-runner-check is missing or reorders checkout, gate or verdict steps')
        consumer, upstream, gate, verdict = steps
        if consumer != expected[names[0]]:
            raise ValueError('use the generated depth-two consumer checkout')
        inputs = upstream['with']
        if (upstream.get('uses') != expected[names[1]]['uses'] or inputs.get('path') != 'anwisa-canon'
                or inputs.get('ref') != pin or inputs.get('repository') != supplier
                or 'if' in upstream or 'continue-on-error' in upstream):
            raise ValueError('the supplier checkout must load anwisa@pin at anwisa-canon')
        for step, name in ((gate, '__GATE_ID__'), (verdict, 'publish verdict')):
            fields = {key: value.replace('__GATE_ID__', 'hosted-runner-check')
                      .replace('__GATE_SCRIPT__', 'scripts/hosted-runner-check.ps1')
                      if isinstance(value, str) else value for key, value in expected[name].items()}
            if step != fields:
                raise ValueError('use the generated tree gate invocation and verdict steps')
        return 'generated'
    except (AttributeError, KeyError, TypeError, ValueError, YAMLError) as exc:
        raise ValueError(
            'ownedWorkflows: .github/workflows/anwisa-gates.yml is missing the language gate contract. '
            'Use the generated pull_request trigger and hosted-runner-check job with fetch-depth: 2 '
            f'in the consumer checkout before updating the pin. Preserve supplier authentication. ({exc})'
        ) from exc


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n', 1)[0])
    parser.add_argument('root', type=Path, help='consumer checkout')
    parser.add_argument('--supplier', required=True, help='repository of the current Anwisa pin')
    parser.add_argument('--pin', required=True, help='current Anwisa pin in the owned workflow')
    args = parser.parse_args()
    try:
        shape = verify(args.root, args.supplier, args.pin)
    except (OSError, ValueError) as exc:
        print(f'comment-language: {exc}', file=sys.stderr)
        return 1
    if shape == 'checkout-free':
        print(CHECKOUT_FREE)
    return 0


if __name__ == '__main__':
    sys.exit(main())
