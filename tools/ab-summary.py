#!/usr/bin/env python3
"""Summarise ab-smc.py JSONL files: runs, failed runs, stale calls, time."""
import collections
import glob
import json
import re
import sys

rows = collections.defaultdict(lambda: {"runs": 0, "fail": 0, "other": 0,
                                        "stale": 0, "calls": 0, "secs": 0.0})
for path in sys.argv[1:] or glob.glob("ab-*.jsonl"):
    for line in open(path):
        r = json.loads(line)
        key = (r["test"].replace("-smc-cross-modify", ""), r["hostcpus"], r["label"])
        row = rows[key]
        row["runs"] += 1
        row["secs"] += r["secs"]
        text = "\n".join(r["out"])
        m = re.search(r"FAIL: (\d+) of (\d+) calls", text)
        if m:
            row["fail"] += 1
            row["stale"] += int(m.group(1))
            row["calls"] += int(m.group(2))
        elif r["rc"] != 0 or "PASS" not in text:
            row["other"] += 1

print(f"{'test':<22}{'host':>5} {'build':<18}{'runs':>5}{'fail':>6}{'other':>6}"
      f" {'stale calls':>21}{'s/run':>7}")
for (test, cpus, label), row in sorted(rows.items()):
    stale = f"{row['stale']}/{row['calls']}" if row["fail"] else "0"
    print(f"{test:<22}{cpus or 'all':>5} {label:<18}{row['runs']:>5}{row['fail']:>6}"
          f"{row['other']:>6} {stale:>21}{row['secs'] / row['runs']:>7.1f}")
