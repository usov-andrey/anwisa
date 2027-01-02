#!/usr/bin/env python3
"""Runs table of the Sortie processes on this Mac.

Reads run_history of each install read-only and prints Markdown: a summary per process and model,
totals per issue, then one row per run that finished in the last 24 hours. No command text, no error
text, no secrets: only time, issue, rule, model, duration, outcome and token counts.
Times to the second and the token split, because the total is almost all
cache reads and says little about cost. In run_history cache reads are part of input and
total = input + output, so uncached input = input - cache reads.
The reason for every pause between two runs of an issue, from sortie.log
events, or derived from state when Sortie logs none (blockers, decisions, busy slots).
Usage: runs-report.py <name>=<install dir>[=<owner/repo>] ...
"""
import json
import re
import sqlite3
import subprocess
import sys
import argparse
from pathlib import Path
from datetime import datetime, timedelta, timezone

sys.path.insert(0, str(Path(__file__).resolve().parent))
from transcripts import adapter, for_run
import process_costs

OUTCOME = {
    "succeeded": "succeeded",
    "failed": "failed",
    "cancelled": "cancelled",
    "ci_failed": "red CI",
    "budget_stopped": "budget",
    "usage_limited": "usage limit",
    "decided": "decided, Sortie closed the session",
}


def report_zone(value):
    """Zone of report times: render input time_zone, else this Mac's own zone."""
    if not value:
        return datetime.now().astimezone().tzinfo, 'local time'
    if value == 'UTC':
        return timezone.utc, 'UTC'
    offset = re.fullmatch(r'([+-])(\d\d):(\d\d)', value)
    if offset:
        delta = timedelta(hours=int(offset[2]), minutes=int(offset[3]))
        return timezone(delta if offset[1] == '+' else -delta), 'UTC' + value
    from zoneinfo import ZoneInfo
    return ZoneInfo(value), value


LOCAL, ZONE_LABEL = report_zone(process_costs.render_input('time_zone'))


def parse(ts):
    # Python 3.9 parses only 3 or 6 fraction digits; Sortie's log writes any number, so drop them.
    return datetime.fromisoformat(re.sub(r"\.\d+", "", ts.replace("Z", "+00:00"))) if ts else None


def seconds(a, b):
    return (b - a).total_seconds() if a and b else None


def mtok(n, digits=1):
    return f"{(n or 0) / 1e6:.{digits}f}"


def split(r):
    """(uncached input, cache reads, output, total) of one run."""
    return (
        (r["input_tokens"] or 0) - (r["cache_read_tokens"] or 0),
        r["cache_read_tokens"] or 0,
        r["output_tokens"] or 0,
        r["total_tokens"] or 0,
    )


def partial(r):
    return not r["tokens_measured"] or (r["unaccounted_turns"] or 0) > 0


def status(r):
    """A decide session ends by closing its own decision issue; Sortie then stops the worker of a
    terminal issue, and run_history records it as cancelled with the cause "issue reached terminal
    state: <state>" (rows written before Sortie 1.33 hold a port_exit error instead). That is the
    normal end, not a failure."""
    error = r["error"] or ""
    if r["rule_name"] == "decide" and r["status"] == "cancelled" and (
            error.startswith("issue reached terminal state: ") or "port_exit" in error):
        return "decided"
    return r["status"]


def read(db, since=None, details=True):
    con = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
    con.row_factory = sqlite3.Row
    rows = con.execute(
        "select rowid as _rowid, * from run_history where completed_at >= ? order by completed_at",
        (since.strftime("%Y-%m-%dT%H:%M:%SZ") if since else '',),
    ).fetchall()
    con.close()
    result = []
    cache = {}
    for row in rows:
        run = dict(row)
        run.setdefault('id', run['_rowid'])
        if not details:
            result.append(run)
            continue
        sessions = for_run(run, cache=cache)
        run['agent'] = adapter(run.get('agent_adapter'))
        run['transcript'] = (f"sessions={len(sessions)} tools={sum(s['tools'] for s in sessions)} "
                             f"finished={sum(s['finished'] for s in sessions)}") if sessions else 'unknown'
        result.append(run)
    return result


# Log events that explain why an issue waited, by message.
PAUSE_EVENTS = {
    "candidate held by budget ceiling": "session or token limit",
    "budget hold notice posted": "session or token limit",
    "run stopped by token ceiling": "session or token limit",
    "no available orchestrator slots, rescheduling retry": "all slots busy",
    "issue parked": "parked (agent reported blocked)",
    "CI passing on current head, continuing to watch": "waiting for CI",
    "CI reaction head changed": "waiting for CI",
    "CI failure detected, scheduling CI fix dispatch": "waiting for CI",
    "worker run failed, scheduling retry": "retry after a run failure",
    "before_run hook failed": "retry after a run failure",
    "before_run deferred": "waiting for head CI",
    "setup deferred without consuming a session": "waiting for head CI",
    "stage hop not made": "stage hop not made (tracker failure)",
}
MIN_PAUSE = 300  # seconds; shorter gaps are the normal hand-off between stages
TICK_COVERAGE = 120  # Like wip-metrics.py: at most two poll intervals per observation.


def config_value(path, key):
    """First `key: value` in an install's WORKFLOW.md front matter, or ''."""
    try:
        for line in open(f"{path}/WORKFLOW.md", encoding="utf-8"):
            m = re.match(rf"\s*{key}:\s*(\S+)", line)
            if m:
                return m.group(1)
    except OSError:
        pass
    return ""


def log_reasons(path, since):
    """Read issue events and slot observations together, including a tick before the window."""
    out = {}
    ticks = []
    try:
        f = open(f"{path}/sortie.log", encoding="utf-8", errors="replace")
    except OSError:
        return out, ticks
    with f:
        for line in f:
            if '"msg"' not in line:
                continue
            try:
                d = json.loads(line)
            except ValueError:
                continue
            msg = d.get("msg")
            reason = PAUSE_EVENTS.get(msg)
            if not reason and msg != "tick completed":
                continue
            try:
                t = parse(d.get("time"))
            except (ValueError, TypeError):
                continue
            if not t:
                continue
            if msg == "tick completed":
                if t >= since - timedelta(seconds=TICK_COVERAGE) and type(d.get("running")) is int:
                    ticks.append((t, d["running"]))
            elif t >= since and d.get("issue_id"):
                out.setdefault(str(d["issue_id"]), []).append((t, reason))
    return out, sorted(ticks)


def slots_over_time(path):
    """The slot limit in force at a time: WORKFLOW.md now, .watchdog/slots-history.jsonl before."""
    current = int(config_value(path, "max_concurrent_agents") or 0)
    changes = []
    try:
        with open(f"{path}/.watchdog/slots-history.jsonl", encoding="utf-8") as f:
            for line in f:
                try:
                    d = json.loads(line)
                    t, before = parse(d["at"]), d["from"]
                except (AttributeError, ValueError, TypeError, KeyError):
                    continue
                if t and t.tzinfo is not None and type(before) is int and before > 0:
                    changes.append((t, before))
    except OSError:
        pass
    changes.sort(key=lambda c: c[0])

    def at(t):
        return next((before for changed, before in changes if t < changed), current)
    return at


def busy_seconds(ticks, slots_at, a, b):
    """Integrate full-slot tick intervals clipped to the pause; missing ticks prove nothing."""
    total = 0.0
    for i, (t, running) in enumerate(ticks):
        if t >= b:
            break
        end = min(t + timedelta(seconds=TICK_COVERAGE), ticks[i + 1][0] if i + 1 < len(ticks) else b, b)
        if running >= slots_at(t) > 0 and end > max(t, a):
            total += (end - max(t, a)).total_seconds()
    return total


def gh_json(*args):
    try:
        res = subprocess.run(["gh", *args], capture_output=True, text=True, timeout=30)
        return json.loads(res.stdout) if res.returncode == 0 and res.stdout.strip() else None
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None


def pauses(name, path, repo, runs, since):
    """Rows (issue ref, start, end, reasons) for every gap of MIN_PAUSE or more between two runs."""
    events, ticks = log_reasons(path, since)
    slots_at = slots_over_time(path)
    decide_for = {}  # original issue -> [(start, end, decision issue)]
    for r in runs:
        if r["rule_name"] != "decide":
            continue
        info = gh_json("issue", "view", r["identifier"], "--repo", repo, "--json", "title") if repo else None
        m = re.search(r"\(task #(\d+)\)", (info or {}).get("title", ""))
        if m:
            decide_for.setdefault(m.group(1), []).append((parse(r["started_at"]), parse(r["completed_at"]), r["identifier"]))
    by_issue = {}
    for r in runs:
        if r["rule_name"] != "decide":
            by_issue.setdefault(r["identifier"], []).append(r)
    rows = []
    blockers = {}
    for ident, rs in by_issue.items():
        rs.sort(key=lambda r: r["started_at"])
        for prev, nxt in zip(rs, rs[1:]):
            a, b = parse(prev["completed_at"]), parse(nxt["started_at"])
            if not a or not b or (b - a).total_seconds() < MIN_PAUSE:
                continue
            why = []
            deferred = []
            seen = set()
            for t, reason in events.get(ident, []):
                if a <= t <= b:
                    if reason == "waiting for head CI":
                        deferred.append(t)
                    if reason not in seen:
                        why.append(reason)
                        seen.add(reason)
            if deferred:
                first, last = min(deferred), max(deferred)
                detail = (f"waiting for head CI (deferrals {first.astimezone(LOCAL):%d.%m %H:%M:%S}"
                          f" — {last.astimezone(LOCAL):%d.%m %H:%M:%S}, {(last - first).total_seconds():.0f} s; "
                          f"ready → start {(b - last).total_seconds():.0f} s)")
                why[why.index("waiting for head CI")] = detail
            busy = busy_seconds(ticks, slots_at, a, b)
            if busy:
                why.append(f"all slots busy (by ticks: {busy / (b - a).total_seconds():.0%} of the pause)")
            if why:
                why = [f"{reason} [log event]" for reason in why]
            else:
                if ident not in blockers and repo:
                    blockers[ident] = gh_json("api", f"repos/{repo}/issues/{ident}/dependencies/blocked_by") or []
                for bl in blockers.get(ident, []):
                    closed = parse(bl.get("closed_at"))
                    if closed and a < closed <= b:
                        why.append(f"blocker #{bl.get('number')} (closed {closed.astimezone(LOCAL):%H:%M}) [inferred]")
            for ds, de, d in decide_for.get(ident, []):
                if ds and ds < b and (de or b) > a:
                    why.append(f"waiting for decision #{d} [inferred]")
            rows.append((name, ident, a, b, why or ["no reason found [inferred]"]))
    return rows


def add(acc, r):
    for i, v in enumerate(split(r)):
        acc[i] += v


def main(args):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('installs', nargs='+')
    parser.add_argument('--since', help='Inclusive completion time (ISO UTC)')
    parser.add_argument('--until', help='Exclusive completion time (ISO UTC)')
    options = parser.parse_args(args)
    until = process_costs.instant(options.until) if options.until else datetime.now(timezone.utc)
    since = process_costs.instant(options.since) if options.since else until - timedelta(hours=24)
    if since >= until:
        parser.error('--since must precede --until')
    runs = []
    gaps = []
    installs = {}
    for arg in options.installs:
        parts = arg.split("=")
        name, path = parts[0], parts[1]
        repo = parts[2] if len(parts) > 2 else ""
        repo = repo or config_value(path, 'project')
        history = read(f"{path}/sortie.db", details=False)
        if repo in installs:
            parser.error('one install per repository is required')
        installs[repo] = (name, history)
        own = [r for r in read(f"{path}/sortie.db", since) if parse(r['completed_at']) < until]
        for r in own:
            ref = f"{repo}#{r['identifier']}" if repo else f"#{r['identifier']}"
            runs.append((name, ref, r))
        for name_, ident, a, b, why in pauses(name, path, repo or config_value(path, "project"), own, since):
            gaps.append((name_, f"{repo}#{ident}" if repo else f"#{ident}", a, b, why))
    records, warnings = process_costs.receipts(gh_json)
    costs, mixed, more_warnings = process_costs.allocate(gh_json, records, installs, since, until)
    sources = {(repo, r['id']): r['process_source'] for repo, (_, history) in installs.items()
               for r in history if r.get('process_source')}
    runs = [(name, 'process rules → ' + sources[(ref.rsplit('#', 1)[0], r['id'])]
             if (ref.rsplit('#', 1)[0], r['id']) in sources else ref, r) for name, ref, r in runs]
    ends = [parse(r["completed_at"]) for _, _, r in runs]
    last = f"{max(ends).astimezone(LOCAL):%Y-%m-%d %H:%M} ({ZONE_LABEL})" if ends else "— (no runs in 24 h)"
    window = f"{since:%Y-%m-%dT%H:%M:%SZ} — {until:%Y-%m-%dT%H:%M:%SZ}" if options.since or options.until else "24 h"

    out = [
        "Auto-updated by `runs-report.py` from the watchdog on the owner's Mac "
        "when a run finishes. Read-only for everyone else; do not comment here.",
        "",
        f"Window: {window}; last run finished {last}. Times are {ZONE_LABEL}, to the second.",
        "",
        "Tokens in millions. Uncached input = input − cache reads (cache reads are part of input); "
        "total = input + output, so \"total\" is almost all cache. "
        "\"partial\" means Sortie did not account for every turn of the run (`tokens_measured=0` or `unaccounted_turns>0`). "
        "Money is not counted. The agent comes from run_history, session facts from its transcript; "
        "unknown means the transcript is unavailable, not that there were no commands.",
        "",
        "## Summary by process and model",
        "",
        "| process | model | runs | succeeded | mean time, min | uncached input | cache | output | total |",
        "|---|---|---:|---:|---:|---:|---:|---:|---:|",
    ]
    groups = {}
    for name, _, r in runs:
        g = groups.setdefault((name, r["configured_model"] or "—"), [0, 0, 0.0, 0, [0, 0, 0, 0]])
        g[0] += 1
        g[1] += status(r) in ("succeeded", "decided")
        s = seconds(parse(r["started_at"]), parse(r["completed_at"]))
        if s is not None:
            g[2] += s
            g[3] += 1
        add(g[4], r)
    for (name, model), (n, ok, ssum, scount, tok) in sorted(groups.items()):
        mean = f"{ssum / scount / 60:.0f}" if scount else "—"
        out.append(
            f"| {name} | {model} | {n} | {ok} | {mean} | {mtok(tok[0], 2)} | {mtok(tok[1])} | "
            f"{mtok(tok[2], 2)} | {mtok(tok[3])} |"
        )
    if not groups:
        out.append("| — | — | 0 | 0 | — | 0.00 | 0.0 | 0.00 | 0.0 |")

    out += [
        "",
        "## By issue",
        "",
        "| process | issue | runs | succeeded | failed | session time, min | uncached input | cache | output | total |",
        "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|",
    ]
    issues = {}
    for name, ref, r in runs:
        g = issues.setdefault((name, ref), [0, 0, 0, 0.0, [0, 0, 0, 0]])
        g[0] += 1
        g[1] += status(r) in ("succeeded", "decided")
        g[2] += status(r) == "failed"
        g[3] += seconds(parse(r["started_at"]), parse(r["completed_at"])) or 0
        add(g[4], r)
    for (name, ref), (n, ok, bad, ssum, tok) in sorted(issues.items(), key=lambda x: -x[1][4][3]):
        out.append(
            f"| {name} | {ref} | {n} | {ok} | {bad} | {ssum / 60:.0f} | {mtok(tok[0], 2)} | "
            f"{mtok(tok[1])} | {mtok(tok[2], 2)} | {mtok(tok[3])} |"
        )
    if not issues:
        out.append("| — | — | 0 | 0 | 0 | 0 | 0.00 | 0.0 | 0.00 | 0.0 |")

    out += [
        "",
        "## Pauses between runs of an issue",
        "",
        f"Gaps of {MIN_PAUSE // 60} min or more between the end of one run of an issue and the start of the next "
        "(decision runs excluded). sortie.log events come first; only without them is a reason inferred "
        "from state: a blocker closed during the gap or a decision in progress for the issue. Every reason "
        "names its source. Busy is the share of the whole pause by tick completed (running ≥ max_concurrent_agents at that time); "
        "a tick holds until the next one, at most 120 s, and missing ticks do not count as busy. "
        "\"ready → start\" runs from the last deferral to the start, not the exact time CI became ready.",
        "",
        "| process | issue | from | to | min | reason |",
        "|---|---|---|---|---:|---|",
    ]
    for name, ref, a, b, why in sorted(gaps, key=lambda g: g[2], reverse=True):
        out.append(
            f"| {name} | {ref} | {a.astimezone(LOCAL):%d.%m %H:%M} | {b.astimezone(LOCAL):%H:%M} | "
            f"{(b - a).total_seconds() / 60:.0f} | {'; '.join(why)} |"
        )
    if not gaps:
        out.append("| — | — | — | — | — | no pauses |")

    out += [
        "",
        "## Runs (newest first)",
        "",
        "| start | end | process | issue | stage | model | time, s | outcome | uncached input | cache | output | total | | agent | transcript |",
        "|---|---|---|---|---|---|---:|---|---:|---:|---:|---:|---|---|---|",
    ]
    for name, ref, r in sorted(runs, key=lambda x: x[2]["completed_at"], reverse=True):
        start = parse(r["started_at"])
        end = parse(r["completed_at"])
        s = seconds(start, end)
        model = r["configured_model"] or "—"
        if r["configured_effort"]:
            model += f" {r['configured_effort']}"
        tok = split(r)
        out.append(
            f"| {start.astimezone(LOCAL):%d.%m %H:%M:%S} | {end.astimezone(LOCAL):%H:%M:%S} | {name} | {ref} | "
            f"{r['rule_name'] or '—'} | {model} | {f'{s:.0f}' if s is not None else '—'} | "
            f"{OUTCOME.get(status(r), status(r))} | {mtok(tok[0], 2)} | {mtok(tok[1])} | "
            f"{mtok(tok[2], 2)} | {mtok(tok[3])} | {'partial' if partial(r) else ''} | {r['agent']} | {r['transcript']} |"
        )
    if not runs:
        out.append("| — | — | — | — | — | — | — | — | — | — | — | — | | — | unknown |")
    print("\n".join(out) + '\n\n' + process_costs.report(costs, mixed, warnings + more_warnings))


if __name__ == "__main__":
    main(sys.argv[1:])
