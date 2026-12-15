#!/usr/bin/env python3
"""The parallel main run's planner and checker (Scripts/main-run/run.sh, docs/comprehensive-tests.md).

Usage:
  mainrun.py plan <list> <weights> <tests-dir> <processes> <plan-dir>
      Splits every test in <list> (`swift test list` output) into jobs: one process each, run one
      after another within a lane, <processes> lanes at once, balanced by <weights>. Writes
      <plan-dir>/jobs.txt
      (`<lane> <job> <target> <predicted-seconds> <units> [<unit>]`, lane `serial` for the serial
      tier) and one <plan-dir>/<job>.filters per job (one --filter regex a line).
      With <processes> 0, every unit is a job of its own (what measure-weights.sh runs).
  mainrun.py check <list> <log-dir>
      Reads every job's xUnit result (<log-dir>/<job>.xml, jobs from <log-dir>/plan/jobs.txt) and
      checks that every test in <list> was reported, run or skipped, exactly once. Prints the jobs'
      times and every failed test. Exit 0 when exactly-once holds and no test failed, 1 when a test
      failed, 2 when a test is missing, repeated or unexpected, or a job left no result.
  mainrun.py weights <log-dir>
      Prints a weights file (Scripts/main-run/measure-weights.sh): from a run of the `plan ... 0`
      plan, each unit's CPU alone less its target's median, scaled so that a target's units add
      up to the CPU of its whole bundle in one process (<log-dir>/whole-<Target>.log).

A unit is what one --filter names, and is never split over processes: a top-level suite with
everything nested in it (`Target.Suite/`), or one test outside any suite (`Target.name(args)`).
"""
import os
import re
import sys
import xml.etree.ElementTree as ET

# The serial tier: units run after the parallel lanes end, one process at a time, each alone.
# Wall-clock benchmarks (their bounds are on elapsed time, so other work beside them fails them):
SERIAL_UNITS = [
    "ReTiCANodeTests.restoringLearnedDestinationsIsLinearInTheTableSize()",
    "ReTiCANodeTests.restoringKnownDestinationsIsLinearInTheTableSize()",
    "ReTiCANodeTests.restoringLearnedPeersIsLinearInTheTableSize()",
    "ReTiCANodeTests.maintenanceSweepOfExpiredTablesIsLinearInTheTableSize()",
    "ReTiCANodeTests.announceScaleAReduceAt40000RowsStaysFlat()",
    "ReTiCANodeTests.announceScaleAKeyedWriteIntoEachTableStaysFlat()",
    "ReTiCATransportTests.splitTableKeepOldWriteIntoADictionaryCopiesOnePiece()",
    "ReTiCATransportTests.splitTableKeepOldInsertIntoASetOfStringsCopiesOnePiece()",
    # Its held-delivery test fails under load only, even beside the rest of its own bundle (2 of 6
    # parallel runs and once in the bundle run whole on 2026-12-03, 0 of 10 alone); about 5 s
    # alone, nearly all of it waiting.
    "ReTiCAInterfacesTests.AutoInterfaceDriverLiveTests/",
    # Its bounds are on what the whole process keeps on its heap and on the instructions it
    # retires per event, so it needs the process to itself; about 14 s alone on a quiet machine.
    "ReTiCANodeTests.LongUptimeScenarioTests/",
]
# Whole targets in the serial tier, each in one process, as a plain `swift test` runs them (less
# any of their units named above, which run alone). The interfaces bundle holds the tests over
# real sockets (`TCPListenerLiveTests`, `theNewerListenSurvivesALateOlderOne`), which failed now
# and then beside busy lanes (2 of 12 parallel runs on 2026-12-03); the bundle is about 3 s. The
# writer race tests need the cooperative pool to themselves (Package.swift).
SERIAL_TARGETS = ["ReTiCAInterfacesTests", "ReTiCAWriterRaceTests"]

# A unit missing from the weights file (a new suite or test) still runs, at this weight in
# seconds of CPU.
DEFAULT_SUITE = 2.0
DEFAULT_TEST = 0.5
# What starting one more process is taken to cost when choosing a lane for a unit.
PROCESS_COST = 1.0


class Test(object):
    """One test, from its `swift test list` name: `Target.Suite/name(args)` or `Target.name(args)`.

    `key` is the (classname, name) its xUnit testcase carries; nested suites join with dots."""

    def __init__(self, text):
        self.name = text
        head, paren, args = text.partition("(")
        parts = head.split("/")
        self.target, _, rest = parts[0].partition(".")
        if len(parts) == 1:
            self.suite = None
            self.key = (self.target, rest + paren + args)
        else:
            self.suite = rest
            self.key = (".".join([parts[0]] + parts[1:-1]), parts[-1] + paren + args)


def read_list(path):
    tests = []
    with open(path) as f:
        for line in f:
            line = line.strip()
            if "(" in line and "." in line:
                tests.append(Test(line))
    return tests


def read_weights(path):
    weights = {}
    if not os.path.exists(path):
        return weights
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            seconds, unit = line.split(" ", 1)
            weights[unit] = float(seconds)
    return weights


def world_suites(tests_dir):
    """The suites that carry `.worldExclusive` on their @Suite, as (target, suite)."""
    found = set()
    for target in sorted(os.listdir(tests_dir)):
        root = os.path.join(tests_dir, target)
        if not os.path.isdir(root):
            continue
        for folder, _, files in os.walk(root):
            for name in files:
                if not name.endswith(".swift"):
                    continue
                with open(os.path.join(folder, name), errors="replace") as f:
                    lines = f.readlines()
                for i, line in enumerate(lines):
                    if "@Suite(" in line and "worldExclusive" in line:
                        for later in lines[i:i + 4]:
                            m = re.search(r"\bstruct\s+(\w+)", later)
                            if m:
                                found.add((target, m.group(1)))
                                break
    return found


def escape(text):
    return re.sub(r"([\\.^$*+?()\[\]{}|])", r"\\\1", text)


def plan(list_path, weights_path, tests_dir, processes, plan_dir):
    tests = read_list(list_path)
    names = set(t.name for t in tests)
    if len(names) != len(tests):
        print("a test is listed twice in %s" % list_path, file=sys.stderr)
        return 2
    weights = read_weights(weights_path)
    worlds = world_suites(tests_dir)

    units = {}  # unit -> dict(target, kind, serial)
    for t in tests:
        unit = t.name if t.suite is None else t.name.split("/")[0] + "/"
        kind = "world" if t.suite is not None and (t.target, t.suite) in worlds else "unit"
        serial = t.target in SERIAL_TARGETS or unit in SERIAL_UNITS
        units.setdefault(unit, dict(target=t.target, kind=kind, serial=serial))
    for unit in SERIAL_UNITS:
        if unit not in units:
            print("warning: serial unit %s is not in the list" % unit, file=sys.stderr)

    def filters(unit):
        if unit.endswith("/"):
            return ["^" + escape(unit)]
        # A test outside any suite: its ID is `Target.name(args)/File.swift:line:column`.
        return ["^" + escape(unit) + "/[^/]*$"]

    def weight(unit):
        if unit in weights:
            return weights[unit]
        return DEFAULT_SUITE if unit.endswith("/") else DEFAULT_TEST

    rows = []  # (lane, job, target, predicted, members)
    parallel = [u for u in units if not units[u]["serial"]]
    serial = [u for u in units if units[u]["serial"]]
    if processes == 0:
        for n, unit in enumerate(sorted(units)):
            rows.append(("u%d" % (n + 1), "u%d" % (n + 1), units[unit]["target"], weight(unit), [unit]))
    else:
        # Longest unit first, each to the lane where it ends soonest, counting a new process.
        lanes = [dict(load=0.0, jobs={}) for _ in range(processes)]
        for unit in sorted(parallel, key=lambda u: (-weight(u), u)):
            group = (units[unit]["target"], units[unit]["kind"])
            best = None
            for i, lane in enumerate(lanes):
                end = lane["load"] + weight(unit) + (0 if group in lane["jobs"] else PROCESS_COST)
                if best is None or end < best[0]:
                    best = (end, i)
            lane = lanes[best[1]]
            lane["load"] = best[0]
            lane["jobs"].setdefault(group, []).append(unit)
        for i, lane in enumerate(lanes):
            # Within a lane the longest process first.
            jobs = sorted(lane["jobs"].items(), key=lambda kv: -sum(weight(u) for u in kv[1]))
            for (target, kind), members in jobs:
                job = "lane%d-%s%s" % (i + 1, target, "-world" if kind == "world" else "")
                rows.append(("lane%d" % (i + 1), job, target, sum(weight(u) for u in members), members))
        n = 0
        for unit in sorted(serial):
            if unit not in SERIAL_UNITS:
                continue
            n += 1
            rows.append(("serial", "serial%d-%s" % (n, units[unit]["target"]),
                         units[unit]["target"], weight(unit), [unit]))
        for target in SERIAL_TARGETS:
            members = sorted(u for u in serial
                             if units[u]["target"] == target and u not in SERIAL_UNITS)
            if members:
                n += 1
                rows.append(("serial", "serial%d-%s" % (n, target), target,
                             sum(weight(u) for u in members), members))

    os.makedirs(plan_dir, exist_ok=True)
    with open(os.path.join(plan_dir, "jobs.txt"), "w") as out:
        for lane, job, target, predicted, members in rows:
            out.write("%s %s %s %.1f %d%s\n" % (lane, job, target, predicted, len(members),
                                                " " + members[0] if len(members) == 1 else ""))
            with open(os.path.join(plan_dir, job + ".filters"), "w") as f:
                for unit in sorted(members):
                    for regex in filters(unit):
                        f.write(regex + "\n")
    with open(os.path.join(plan_dir, "units.txt"), "w") as out:
        for lane, job, target, predicted, members in rows:
            for unit in sorted(members):
                out.write("%s %.1f %s\n" % (job, weight(unit), unit))
    if processes:
        loads = {}
        for lane, job, target, predicted, members in rows:
            loads.setdefault(lane, []).append(predicted)
        for lane in sorted(loads, key=lambda l: (l == "serial", len(l), l)):
            print("%s: predicted %.0f s of CPU in %d processes" % (lane, sum(loads[lane]), len(loads[lane])))
    else:
        print("%d units, one job each" % len(rows))
    return 0


def read_jobs(log_dir):
    jobs = []
    with open(os.path.join(log_dir, "plan", "jobs.txt")) as f:
        for line in f:
            fields = line.split()
            if len(fields) >= 5:
                jobs.append((fields[0], fields[1], fields[5] if len(fields) > 5 else None))
    return jobs


def job_line(log_path):
    """The `exit <code> wall <s> s cpu: user <u> sys <s>` line the runner appends to a job's log."""
    try:
        with open(log_path, errors="replace") as f:
            lines = f.read().splitlines()
    except IOError:
        return None, ""
    run = ""
    for line in lines:
        if "Test run with" in line:
            run = line
    for line in reversed(lines):
        m = re.match(r"exit (\d+) wall (\d+) s cpu: user ([0-9.]+) sys ([0-9.]+)", line)
        if m:
            return (int(m.group(1)), int(m.group(2)), float(m.group(3)) + float(m.group(4))), run
    return None, run


def check(list_path, log_dir):
    tests = read_list(list_path)
    expected = dict((t.key, t.name) for t in tests)
    seen = {}       # key -> [job, ...]
    failed = []     # (name, job, message)
    passed = skipped = 0
    no_result = []
    total_cpu = 0.0
    print("jobs (lane, job, exit, wall, CPU, tests):")
    for lane, job, _ in read_jobs(log_dir):
        times, run = job_line(os.path.join(log_dir, job + ".log"))
        if times:
            total_cpu += times[2]
            print("  %-7s %-34s exit %-3d %4d s wall %6.1f s CPU  %s"
                  % (lane, job, times[0], times[1], times[2], re.sub(r"^\S+\s+", "", run)))
        else:
            print("  %-7s %-34s did not finish" % (lane, job))
        xml_path = os.path.join(log_dir, job + ".xml")
        if not os.path.exists(xml_path):
            no_result.append(job)
            continue
        try:
            root = ET.parse(xml_path).getroot()
        except ET.ParseError as e:
            no_result.append(job)
            print("  %s: unreadable result file: %s" % (job, e))
            continue
        for case in root.iter("testcase"):
            key = (case.get("classname"), case.get("name"))
            seen.setdefault(key, []).append(job)
            failure = case.find("failure")
            if failure is not None:
                failed.append((expected.get(key, "%s/%s" % key), job, failure.get("message", "")))
            elif case.find("skipped") is not None or case.get("time") is None:
                skipped += 1
            else:
                passed += 1
    print("total CPU of all jobs: %.0f s" % total_cpu)

    missing = sorted(name for key, name in expected.items() if key not in seen)
    repeated = sorted((expected.get(k, "%s/%s" % k), v) for k, v in seen.items() if len(v) > 1)
    unexpected = sorted("%s/%s" % k for k in seen if k not in expected)
    print("exactly once: %d listed, %d reported (%d passed, %d skipped, %d failed), "
          "%d missing, %d repeated, %d unexpected"
          % (len(expected), sum(len(v) for v in seen.values()), passed, skipped, len(failed),
             len(missing), len(repeated), len(unexpected)))
    for job in no_result:
        print("NO RESULT FILE: %s (crashed or did not start; its tests count as missing)" % job)
    for name, job, message in sorted(failed):
        print("FAILED: %s [%s] %s" % (name, job, message[:300].replace("\n", " ")))
    for name in missing:
        print("MISSING: %s" % name)
    for name, jobs in repeated:
        print("REPEATED: %s in %s" % (name, ", ".join(jobs)))
    for name in unexpected:
        print("UNEXPECTED: %s" % name)
    if missing or repeated or unexpected or no_result:
        print("exactly-once check FAILED")
        return 2
    print("exactly-once check passed")
    return 1 if failed else 0


def weights_cmd(log_dir):
    alone = {}  # target -> {unit: CPU}
    for _, job, unit in read_jobs(log_dir):
        times, _ = job_line(os.path.join(log_dir, job + ".log"))
        if unit and times:
            alone.setdefault(unit.split(".", 1)[0], {})[unit] = times[2]
    for target in sorted(alone):
        costs = alone[target]
        ordered = sorted(costs.values())
        median = ordered[(len(ordered) - 1) // 2]
        excess = dict((u, max(0.01, c - median)) for u, c in costs.items())
        whole, _ = job_line(os.path.join(log_dir, "whole-%s.log" % target))
        scale = whole[2] / sum(excess.values()) if whole else 1.0
        print("# %s: %d units, %.1f s CPU alone, median %.2f s, whole bundle %s s CPU, scale %.3f"
              % (target, len(costs), sum(ordered), median,
                 "%.1f" % whole[2] if whole else "not measured", scale))
        for unit in sorted(excess):
            print("%.3f %s" % (excess[unit] * scale, unit))
    return 0


def main(argv):
    if len(argv) == 6 and argv[0] == "plan":
        return plan(argv[1], argv[2], argv[3], int(argv[4]), argv[5])
    if len(argv) == 3 and argv[0] == "check":
        return check(argv[1], argv[2])
    if len(argv) == 2 and argv[0] == "weights":
        return weights_cmd(argv[1])
    print(__doc__, file=sys.stderr)
    return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
