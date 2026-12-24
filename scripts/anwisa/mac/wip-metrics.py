#!/usr/bin/env python3
"""Day figures for the work-in-progress limit check (compare a day with the limit against the day
before it).

For the window [start, end) of this install it prints:
- idle minutes: Sortie ticks with no running session, and of those the ticks where a candidate was
  neither held by blockers nor by the budget (a task was available);
- merged PRs of the implementer (feature/issue-N), from GitHub;
- conflict reworks: merge-conflict reactions (distinct issue and fingerprint) and conflict rebase
  dispatches, from sortie.log.
Usage: wip-metrics.py <start ISO> <end ISO>   (times with offset, e.g. 2026-10-23T16:30:00+07:00)
"""
import json
import re
import subprocess
import sys
from datetime import datetime, timedelta

INSTALL_DIR = "@DIR@"
REPO = "@REPO@"


def parse(ts):
    return datetime.fromisoformat(re.sub(r"\.\d+", "", ts.replace("Z", "+00:00")))


def main(start, end):
    idle = idle_available = 0.0
    prev = None
    reactions = set()
    rebases = 0
    with open(f"{INSTALL_DIR}/sortie.log", encoding="utf-8", errors="replace") as f:
        for line in f:
            if '"msg":"' not in line:
                continue
            try:
                d = json.loads(line)
            except ValueError:
                continue
            t = parse(d["time"])
            if not start <= t < end:
                continue
            msg = d.get("msg")
            if msg == "tick completed":
                # A tick stands for the time up to the next one, at most two poll intervals.
                if prev is not None:
                    pt, pd = prev
                    minutes = min((t - pt).total_seconds(), 120) / 60
                    if pd.get("running", 0) == 0:
                        idle += minutes
                        free = pd.get("candidates", 0) - pd.get("held_by_blockers", 0) - pd.get("budget_exhausted", 0)
                        if free > 0:
                            idle_available += minutes
                prev = (t, d)
            elif msg == "reaction triage started" and d.get("reaction_kind") == "merge-conflict":
                reactions.add((d.get("issue_id"), d.get("fingerprint")))
            elif msg == "merge conflict detected, scheduling rebase dispatch":
                rebases += 1
    res = subprocess.run(
        ["gh", "pr", "list", "--repo", REPO, "--state", "merged", "--limit", "200",
         "--search", f"merged:{start.isoformat()}..{end.isoformat()}", "--json", "number,headRefName"],
        capture_output=True, text=True, timeout=60,
    )
    prs = json.loads(res.stdout or "[]") if res.returncode == 0 else []
    merged = [p["number"] for p in prs if re.fullmatch(r"feature/issue-\d+", p["headRefName"])]
    print(json.dumps({
        "window": [start.isoformat(), end.isoformat()],
        "idle_minutes": round(idle),
        "idle_minutes_task_available": round(idle_available),
        "merged_prs": len(merged),
        "merged": sorted(merged),
        "conflict_reactions": len(reactions),
        "conflict_rebase_dispatches": rebases,
    }, ensure_ascii=False))


if __name__ == "__main__":
    a = parse(sys.argv[1])
    b = parse(sys.argv[2]) if len(sys.argv) > 2 else a + timedelta(hours=24)
    main(a, b)
