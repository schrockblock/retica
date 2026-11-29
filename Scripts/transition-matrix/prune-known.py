#!/usr/bin/env python3
"""Drop the entries of InterfaceTransitionKnownIssues.swift whose clause no longer fails.

Usage: Scripts/transition-matrix/prune-known.py <known.swift> <issues> <failures.tsv> [<failures.tsv> ...]

  <known.swift>    Tests/ReTiCANodeTests/InterfaceTransitionKnownIssues.swift (rewritten in place)
  <issues>         comma-separated issue ids to prune, e.g. IS-21,IS-22,IS-25
  <failures.tsv>   `failures.py` output of FULL runs of every suite

An entry of a pruned issue is kept when its (clause, cell) is KNOWN (it still failed and was
recorded) in at least one run, and dropped otherwise; entries of other issues are kept as they are.
Printed: per issue, what was dropped and kept; KEPT entries; entries of other issues that did not
fail (OTHER-ISSUE-NOT-FAILING); NEW-FAIL lines (failures no entry wraps, which this script does not
add); and the count of cells with a known issue that was not recorded. Written for Task 11b
(IS-21, IS-22, IS-25); the issue list was a constant there.
"""
import re
import sys

path = sys.argv[1]
ours = set(sys.argv[2].split(","))
entry_re = re.compile(r'^\s+"([^|]+)\|(.+)": \("(IS-\d+)", (true|false)\),$')
lines = open(path, encoding="utf-8").read().split("\n")
known_seen = set()
fails = []
notrecorded = set()
for tsv in sys.argv[3:]:
    for line in open(tsv, encoding="utf-8"):
        p = line.rstrip("\n").split("\t")
        if p[0] == "KNOWN":
            known_seen.add((p[1], p[2]))
        elif p[0] == "FAIL":
            fails.append((p[1], p[2], p[3] if len(p) > 3 else ""))
        elif p[0] == "NOTRECORDED":
            notrecorded.add(p[1])
out, kept, dropped, others_passing = [], [], [], []
for line in lines:
    m = entry_re.match(line)
    if not m:
        out.append(line)
        continue
    clause, cell, issue, intermittent = m.groups()
    if issue in ours and (clause, cell) not in known_seen:
        dropped.append((issue, clause, cell, intermittent))
        continue
    if issue in ours:
        kept.append((issue, clause, cell, intermittent))
    elif (clause, cell) not in known_seen:
        others_passing.append((issue, clause, cell, intermittent))
    out.append(line)
open(path, "w", encoding="utf-8").write("\n".join(out))
for issue in sorted(ours):
    d = [x for x in dropped if x[0] == issue]
    k = [x for x in kept if x[0] == issue]
    print(f"{issue}: dropped {len(d)} clauses on {len({x[2] for x in d})} cells; kept {len(k)} clauses on {len({x[2] for x in k})} cells")
for x in kept:
    print("KEPT", *x)
for x in others_passing:
    print("OTHER-ISSUE-NOT-FAILING", *x)
for x in fails:
    print("NEW-FAIL", *x)
print("cells with a not-recorded known issue:", len(notrecorded))
