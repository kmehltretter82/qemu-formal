#!/usr/bin/env python3
"""Run one QEMU command line RUNS times; one JSON line per run.

usage: ab-bin.py LABEL RUNS HOSTCPUS -- QEMU-COMMAND...

HOSTCPUS > 0 pins each parallel run to its own block of that many host
CPUs; 0 runs ncpu/4 at a time unpinned.  Output: ~/w/results/bin-LABEL-cN.jsonl
"""
import json
import os
import queue
import re
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor

sep = sys.argv.index("--")
label, runs, hostcpus = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
cmd = sys.argv[sep + 1:]
ncpu = os.cpu_count()
slots = max(1, ncpu // (hostcpus if hostcpus else 4))
free = queue.Queue()
for i in range(slots):
    free.put(i)
keep = re.compile(r"FAIL|PASS|stale|calls|harts|cpus|readers|rounds", re.I)
os.makedirs(os.path.expanduser("~/w/results"), exist_ok=True)
out = os.path.expanduser(f"~/w/results/bin-{label}-c{hostcpus}.jsonl")


def one(n):
    slot = free.get()
    try:
        c = list(cmd)
        if hostcpus:
            first = slot * hostcpus
            c = ["taskset", "-c", f"{first}-{first + hostcpus - 1}"] + c
        t0 = time.monotonic()
        try:
            p = subprocess.run(c, capture_output=True, text=True, timeout=900)
            rc, text = p.returncode, p.stdout + p.stderr
        except subprocess.TimeoutExpired as e:
            text = e.stdout or ""
            if isinstance(text, bytes):
                text = text.decode(errors="replace")
            rc = "timeout"
        lines = [l for l in text.splitlines() if keep.search(l)][:12]
        return {"test": label, "label": label, "hostcpus": hostcpus, "run": n,
                "rc": rc, "secs": round(time.monotonic() - t0, 1), "out": lines}
    finally:
        free.put(slot)


with open(out, "a") as f, ThreadPoolExecutor(max_workers=slots) as ex:
    for rec in ex.map(one, range(runs)):
        f.write(json.dumps(rec) + "\n")
        f.flush()
        print(rec["run"], rec["rc"], rec["secs"], "|",
              " ; ".join(l for l in rec["out"] if re.search("FAIL|PASS", l)), flush=True)
print("AB-DONE", out)
