"""Run the PR light gates and stream Linux host samples into their Actions log."""

import json
import os
from pathlib import Path
import subprocess
import sys
import time


SAMPLE_SECONDS = 10


def cpu_pressure():
    try:
        with Path('/proc/pressure/cpu').open() as source:
            # The first row is "some" pressure. avg10 is the 10-second stall percentage.
            return float(source.readline().split()[1].split('=')[1])
    except (OSError, ValueError, IndexError):
        return None


def report(**fields):
    print('[light-gates-host] ' + json.dumps(fields), flush=True)


def run(command):
    started = time.monotonic()
    affinity = len(os.sched_getaffinity(0)) if hasattr(os, 'sched_getaffinity') else None
    report(logical_cpus=os.cpu_count(), affinity_cpus=affinity,
           sample_interval_seconds=SAMPLE_SECONDS)

    def sample():
        load = os.getloadavg()[0]
        report(elapsed_seconds=round(time.monotonic() - started, 2), load_1m=load,
               cpu_pressure_some_avg10_pct=cpu_pressure())
        return load

    # Log samples before each wait so they survive a step timeout. The child writes its
    # gate timing and verdict directly to the same log, including the last gate started.
    loads = [sample()]
    with subprocess.Popen(command, env={**os.environ, 'ANWISA_VERIFY_TRACE_STAGES': '1'}) as gates:
        while True:
            try:
                code = gates.wait(timeout=SAMPLE_SECONDS)
                break
            except subprocess.TimeoutExpired:
                loads.append(sample())

    report(elapsed_seconds=round(time.monotonic() - started, 2), samples=len(loads),
           mean_load_1m=round(sum(loads) / len(loads), 2), exit_code=code)
    return code if code >= 0 else 128 - code


if __name__ == '__main__':
    sys.exit(run(sys.argv[1:]))
