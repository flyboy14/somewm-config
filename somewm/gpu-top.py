#!/usr/bin/env python3
"""GPU users right now: "<percent> <pid> <name>" per process, busiest first.
Reads the kernel's per-client DRM counters (fdinfo, xe driver) twice."""
import os, sys, time

ENGINES = ("rcs", "ccs", "vcs", "vecs", "bcs")

def snap():
    out = {}
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            fds = os.listdir(f"/proc/{pid}/fd")
        except OSError:
            continue
        for fd in fds:
            try:
                if "/dev/dri/" not in os.readlink(f"/proc/{pid}/fd/{fd}"):
                    continue
                with open(f"/proc/{pid}/fdinfo/{fd}") as f:
                    kv = dict(l.split(":", 1) for l in f if ":" in l)
            except OSError:
                continue
            c = {k: int(v.split()[0]) for k, v in kv.items() if "cycles" in k}
            out[kv.get("drm-client-id", "?").strip()] = (pid, c)
    return out

a = snap()
time.sleep(float(sys.argv[1]) if len(sys.argv) > 1 else 1)
b = snap()
use = {}
for cid, (pid, c) in b.items():
    if cid not in a:
        continue
    old = a[cid][1]
    best = 0
    for e in ENGINES:
        total = c.get("drm-total-cycles-" + e, 0) - old.get("drm-total-cycles-" + e, 0)
        if total > 0:
            best = max(best, 100 * (c["drm-cycles-" + e] - old.get("drm-cycles-" + e, 0)) / total)
    use[pid] = use.get(pid, 0) + best
for pid, pct in sorted(use.items(), key=lambda x: -x[1])[:5]:
    if pct >= 1:
        try:
            name = open(f"/proc/{pid}/comm").read().strip()
        except OSError:
            continue
        print(f"{pct:.0f} {pid} {name}")
