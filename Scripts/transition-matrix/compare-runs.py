#!/usr/bin/env python3
"""Compare the interface transition matrix's CELL lines of two runs (base against fix).

Usage: Scripts/transition-matrix/compare-runs.py <base-run-dir> <fix-run-dir> [fast|all]

For every cell both runs measured, compares the virtual time (took/pushed/stored), alice's path
requests and full announces (and link requests and radio frames where both runs print them). With
`fast` (default) only cells whose two media are both fast (TCP hub, uplink, LAN, TCP server, BLE)
are listed; every other cell is summarised. Written for Task 11b's cost guard.
"""
import os
import re
import sys

FAST = {"hub", "uplink", "lan", "tcpServer", "ble"}
cell_re = re.compile(r"^CELL (.+?) (took|pushed|stored|collected) (\S+)(.*)$")
KEYS = ("requests", "full", "inbox", "links", "frames")
num_re = {k: re.compile(rf"\b{k} (\d+)") for k in KEYS}


def load(run):
    cells = {}
    for name in sorted(os.listdir(run)):
        if not name.endswith(".log"):
            continue
        for line in open(os.path.join(run, name), encoding="utf-8", errors="replace"):
            m = cell_re.match(line.strip())
            if not m:
                continue
            desc, kind, value, rest = m.groups()
            nums = {k: (int(r.search(rest).group(1)) if r.search(rest) else None) for k, r in num_re.items()}
            cells[(desc, kind)] = (value, nums, rest)
    return cells


def media(desc):
    route = desc.split(" ")[0]
    if "→" not in route:
        return None, None
    a, b = route.split("→")
    return a, b


def fval(v):
    try:
        return float(v)
    except ValueError:
        return None


base = load(sys.argv[1])
fix = load(sys.argv[2])
mode = sys.argv[3] if len(sys.argv) > 3 else "fast"
groups = {"fast": [], "other": []}
for key in sorted(set(base) & set(fix)):
    a, b = media(key[0])
    fast = a in FAST and b in FAST
    groups["fast" if fast else "other"].append(key)

for gname, keys in groups.items():
    same = slower = faster = more_req = fewer_req = more_full = 0
    changed = []
    for key in keys:
        bv, bn, _ = base[key]
        fv, fn, _ = fix[key]
        bt, ft = fval(bv), fval(fv)
        line = []
        if bt is None or ft is None:
            if bv != fv:
                line.append(f"{key[1]} {bv} -> {fv}")
        elif ft > bt + 1e-9:
            slower += 1
            line.append(f"{key[1]} {bv} -> {fv} (slower)")
        elif ft < bt - 1e-9:
            faster += 1
            line.append(f"{key[1]} {bv} -> {fv} (faster)")
        for k in ("requests", "full", "links", "frames"):
            if bn[k] is not None and fn[k] is not None and bn[k] != fn[k]:
                if k == "requests":
                    more_req += fn[k] > bn[k]
                    fewer_req += fn[k] < bn[k]
                elif k == "full":
                    more_full += fn[k] > bn[k]
                line.append(f"{k} {bn[k]} -> {fn[k]}")
        if line:
            changed.append((key, line))
        else:
            same += 1
    print(f"== {gname}: {len(keys)} cells compared; identical {same}; slower {slower}; faster {faster}; "
          f"more requests {more_req}; fewer requests {fewer_req}; more full announces {more_full}")
    if gname == "fast" or mode == "all":
        for key, line in changed:
            print("  ", key[0], "|", "; ".join(line))
only_base = set(base) - set(fix)
only_fix = set(fix) - set(base)
print(f"cells only in base: {len(only_base)}, only in fix: {len(only_fix)}")
