#!/usr/bin/env python3
"""Condense a TLC error trace to one line per step.

usage: trace-diff.py TLC-LOG...

Each step shows the action that TLC took and the variables it changed.
The first line shows the whole initial state.
"""
import re
import sys

for path in sys.argv[1:]:
    text = open(path).read()
    m = re.search(r"^Error: (Invariant \S+ is violated|Deadlock reached)", text, re.M)
    if not m:
        print(f"== {path}: no violation")
        continue
    print(f"== {path}: {m.group(1)}")
    blocks = re.split(r"^State (\d+): ", text[m.end():], flags=re.M)
    prev = {}
    for i in range(1, len(blocks), 2):
        body = blocks[i + 1]
        head, _, rest = body.partition("\n")
        rest = rest.split("\n\n")[0]  # TLC's summary follows the last state
        act = re.match(r"<(\w+)", head)
        act = act.group(1) if act else head.strip()
        cur = {}
        for vm in re.finditer(r"^/\\ (\w+) = (.*?)(?=^/\\ |\Z)", rest, re.M | re.S):
            cur[vm.group(1)] = " ".join(vm.group(2).split())
        if not cur:
            continue
        diff = {k: v for k, v in cur.items() if prev.get(k) != v}
        if act.startswith("Initial"):
            print(f"  {blocks[i]:>2} Init  " + "; ".join(f"{k}={v}" for k, v in cur.items()))
        else:
            print(f"  {blocks[i]:>2} {act:<14}" + "; ".join(
                f"{k}={v}" for k, v in diff.items() if k not in ("iter", "xiter")))
        prev = cur
