"""Sample the Linux runner host while verify runs, so a timeout can be put down to load or to a test.

Every 30 s one `[template-host]` sample; on SIGTERM (the workflow's EXIT trap) one
`[template-host] summary` line with the mean and p90 1-min load and the mean CPU pressure.
"""

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import signal
import socket
import statistics
import subprocess
import time


def worker_load():
    # Read process names and numeric fields only. Job commands and environment are private.
    output = subprocess.check_output(
        ['ps', '-e', '-o', 'pid=,ppid=,etimes=,pcpu=,comm='],
        env={**os.environ, 'LC_ALL': 'C'}, text=True, timeout=5,
    )
    processes = {}
    workers = {}
    for line in output.splitlines():
        pid, parent, age, cpu, name = line.split(maxsplit=4)
        pid = int(pid)
        processes[pid] = (int(parent), float(cpu))
        if name == 'Runner.Worker':
            workers[pid] = {'pid': pid, 'age_seconds': int(age), 'tree_lifetime_cpu_pct': 0.0}

    own_worker = os.getpid()
    while own_worker in processes and own_worker not in workers:
        own_worker = processes[own_worker][0]

    for pid, (_, cpu) in processes.items():
        while pid in processes and pid not in workers:
            pid = processes[pid][0]
        if pid in workers:
            workers[pid]['tree_lifetime_cpu_pct'] += cpu

    for pid, worker in workers.items():
        worker['current_job'] = pid == own_worker if own_worker in workers else None
        worker['tree_lifetime_cpu_pct'] = round(worker['tree_lifetime_cpu_pct'], 1)
    return list(workers.values())


def cpu_pressure():
    try:
        with Path('/proc/pressure/cpu').open() as source:
            # The first row is "some" CPU pressure. avg10 is the 10-second stall percentage.
            return float(source.readline().split()[1].split('=')[1])
    except (OSError, ValueError, IndexError):
        return None


def summary(loads, pressures):
    ordered = sorted(loads)
    result = {'summary': True, 'samples': len(loads), 'logical_cpus': os.cpu_count()}
    if ordered:
        result['load1_mean'] = round(statistics.mean(ordered), 1)
        result['load1_p90'] = round(ordered[min(len(ordered) - 1, int(0.9 * len(ordered)))], 1)
    if pressures:
        result['cpu_pressure_some_avg10_mean_pct'] = round(statistics.mean(pressures), 1)
    return '[template-host] summary ' + json.dumps(result)


def main():
    loads, pressures = [], []

    def stop(_signum, _frame):
        print(summary(loads, pressures), flush=True)
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, stop)
    print('[template-host] ' + json.dumps({
        'runner': os.environ.get('RUNNER_NAME'), 'host': socket.gethostname(),
        'logical_cpus': os.cpu_count(), 'affinity_cpus': len(os.sched_getaffinity(0)),
        'sample_interval_seconds': 30,
    }))
    while True:
        sample = {
            'utc': datetime.now(timezone.utc).isoformat(timespec='seconds'),
            'load_average': os.getloadavg(), 'cpu_pressure_some_avg10_pct': cpu_pressure(),
        }
        try:
            sample['workers'] = worker_load()
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            sample.update(workers=None, worker_error=type(error).__name__)
        loads.append(sample['load_average'][0])
        if sample['cpu_pressure_some_avg10_pct'] is not None:
            pressures.append(sample['cpu_pressure_some_avg10_pct'])
        print('[template-host] ' + json.dumps(sample), flush=True)
        time.sleep(30)


if __name__ == '__main__':
    main()
