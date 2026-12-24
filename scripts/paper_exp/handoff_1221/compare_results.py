#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Compare a re-run result JSON with the committed one.

    python compare_results.py <committed.json> <rerun.json> [--show N]

Fields whose name says they are a wall-clock time, a speed-up, a memory peak, a date or a path are
"machine" fields: they are counted and their largest relative change is printed, but a difference
there is expected.  Every other difference is printed; exit code 1 when there is one.
"""
import json
import re
import sys

MACHINE = re.compile(
    r"(_ms$|_us$|_ns$|_s$|_sec|_ms_|wall|time|timing|speedup|speed_up|_x$|mem|_kb|rss|date|path|source|_msg$|^summary$|^output$|workspace|"
    r"dir$|file$|_bin$|host|median|min_|max_|mean_|stdev|throughput|per_sec|tail$|ratio_vs|hours|toolchain|tools$)", re.I)


def walk(a, b, path, machine, out):
    key = path.rsplit(".", 1)[-1] if path else ""
    machine = machine or bool(MACHINE.search(re.sub(r"\[\d+\]$", "", key)))
    if isinstance(a, dict) and isinstance(b, dict):
        for k in sorted(set(a) | set(b)):
            if k not in a or k not in b:
                out.append((machine, path + "." + k, "<absent>" if k not in a else "<present>",
                            "<absent>" if k not in b else "<present>"))
            else:
                walk(a[k], b[k], path + "." + k, machine, out)
    elif isinstance(a, list) and isinstance(b, list):
        if len(a) != len(b):
            out.append((machine, path, "len %d" % len(a), "len %d" % len(b)))
        for i, (x, y) in enumerate(zip(a, b)):
            walk(x, y, "%s[%d]" % (path, i), machine, out)
    elif a != b:
        out.append((machine, path, a, b))


def main():
    show = 40
    args = [x for x in sys.argv[1:] if not x.startswith("--")]
    if "--show" in sys.argv:
        show = int(sys.argv[sys.argv.index("--show") + 1])
        args = [x for x in args if x != str(show)]
    a = json.load(open(args[0], encoding="utf-8"))
    b = json.load(open(args[1], encoding="utf-8"))
    out = []
    walk(a, b, "", False, out)
    hard = [d for d in out if not d[0]]
    soft = [d for d in out if d[0]]
    worst = 0.0
    for _, _, x, y in soft:
        if isinstance(x, (int, float)) and isinstance(y, (int, float)) and not isinstance(x, bool) and x:
            worst = max(worst, abs(y - x) / abs(x))
    print("machine fields that differ: %d (largest relative change %.1f%%)" % (len(soft), 100 * worst))
    print("other fields that differ:   %d" % len(hard))
    for _, p, x, y in hard[:show]:
        print("  %s: %s -> %s" % (p, str(x)[:90], str(y)[:90]))
    if len(hard) > show:
        print("  ... %d more" % (len(hard) - show))
    return 1 if hard else 0


if __name__ == "__main__":
    sys.exit(main())
