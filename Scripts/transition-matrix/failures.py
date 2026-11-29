#!/usr/bin/env python3
"""List every failed clause of an interface transition matrix run as TSV lines.

Usage: Scripts/transition-matrix/failures.py <run-dir> [<out.tsv>]

<run-dir> holds one swift-testing log per suite (`<Suite>.log`, the output of the testing helper run
with `--filter ReTiCANodeTests.<Suite>`). Each line is one of:
  FAIL<TAB>clause<TAB>cell<TAB>comment        a failure no known issue wraps
  KNOWN<TAB>clause<TAB>cell<TAB>comment       a failure a known issue wrapped (it still fails)
  NOTRECORDED<TAB>cell<TAB>...                a known issue whose expectation passed
The clause names are `TransitionClause`'s (InterfaceTransitionMatrixTests.swift), read from the
expectation's comment. Feed the output to `prune-known.py`.
"""
import os
import re
import sys

run = sys.argv[1]
if len(sys.argv) > 2:
    sys.stdout = open(sys.argv[2], "w", encoding="utf-8")
issue_re = re.compile(r"recorded an issue with 1 argument cell → (.+?) at InterfaceTransitionMatrixTests\.swift:(\d+)")
known_re = re.compile(r"recorded a known issue with 1 argument cell → (.+?) at InterfaceTransitionMatrixTests\.swift:(\d+)")
rules = [
    ("alice is told it was delivered by the extension", "pushProof"),
    ("accepted (IS-20", "accepted"), ("accepted (IS-26", "accepted"),
    ("alice is told it was delivered, and nothing else", "outcome"),
    ("alice is told it was delivered, never failed", "outcome"),
    ("bob's inbox holds it once", "inbox"),
    ("it arrived by", "medium"),
    ("the hub's push delivered it", "medium"),
    ("confirmed within", "bound"), ("pushed within", "bound"), ("stored within", "bound"),
    ("path requests", "requests"), ("full announces", "announces"), ("request spacing", "spacing"),
    ("link requests", "links"),
    ("the propagated copy was uploaded", "uploads"),
    ("the node took it", "stored"), ("never failed", "neverFailed"),
    ("stored on the node once", "outcome"), ("bob gets it after he wakes", "collected"),
    ("nothing reached bob", "inbox"), ("the hub was handed", "pushed"), ("once:", "inbox"),
]


def clause(comment):
    for prefix, name in rules:
        if comment.startswith(prefix):
            return name
    return "?"


for name in sorted(os.listdir(run)):
    if not name.endswith(".log"):
        continue
    with open(os.path.join(run, name), encoding="utf-8", errors="replace") as f:
        lines = f.read().split("\n")
    for i, line in enumerate(lines):
        m = issue_re.search(line)
        k = known_re.search(line)
        if m:
            nxt = lines[i + 1].lstrip("􀄵 ").strip() if i + 1 < len(lines) else ""
            if nxt.startswith("Known issue was not recorded"):
                print(f"NOTRECORDED\t{m.group(1)}\tline {m.group(2)}")
                continue
            if nxt.startswith("IS-"):
                print(f"NOTRECORDED\t{m.group(1)}\t{nxt[:6]} line {m.group(2)}")
                continue
            print(f"FAIL\t{clause(nxt)}\t{m.group(1)}\t{nxt}")
        elif k:
            # The comment of the expectation follows the known-issue comment.
            comment = ""
            for j in range(i + 1, min(i + 4, len(lines))):
                c = lines[j].lstrip("􀄵 ").strip()
                if not c.startswith("IS-") and c:
                    comment = c
                    break
            print(f"KNOWN\t{clause(comment)}\t{k.group(1)}\t{comment}")
