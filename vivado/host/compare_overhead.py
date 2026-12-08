#!/usr/bin/env python3
"""Compare the kernel-start overhead tests (make run-v1 / run-v2 / run-v3, or make run-overhead).

  version 1 (start_overhead_v1): host sets ap_start of vadd_push for every call
  version 2 (start_overhead_v2): vadd_persist started once, waits for the host's data (in-band job header)
  version 3 (start_overhead_v3): vadd_free free-running (ap_ctrl_none), no control registers; optional: its
                                 columns are printed only if its CSV exists

Both detect the result the same way (last output word in host memory), so per buffer size:
  start cost  = v1.result - v2.result   what launching with args + ap_start adds before the result is there
  call cost   = v1.call   - v2.result   what a whole v1 call adds (also ap_done read + ap_continue) before
                                        the next call can be launched
  first-call  = first - warm median, per version: the first-execution overhead (should be ~0 in this flow)
  v2 - v3     = v2.result - v3.result: what remains of having a control interface at all (v2 and v3 do the
                same work per call; expected ~0, so any difference is noise or the kernel itself)

  python3 host/compare_overhead.py [v1.csv] [v2.csv] [v3.csv]
"""
import csv
import math
import sys


def load(path):
    rows = {}
    with open(path, newline="") as f:
        for r in csv.DictReader(f):
            rows[(int(r["bytes_per_buffer"]), r["metric"])] = r
            variant = r["variant"]
    return rows, variant


def num(r, k):
    try:
        v = float(r[k])
    except (KeyError, TypeError, ValueError):
        return math.nan
    return v


def label(b):
    if b >= 1 << 20 and b % (1 << 20) == 0:
        return f"{b >> 20} MiB"
    if b >= 1024 and b % 1024 == 0:
        return f"{b >> 10} KiB"
    return f"{b} B"


def main():
    p1 = sys.argv[1] if len(sys.argv) > 1 else "results/start_overhead_v1.csv"
    p2 = sys.argv[2] if len(sys.argv) > 2 else "results/start_overhead_v2.csv"
    p3 = sys.argv[3] if len(sys.argv) > 3 else "results/start_overhead_v3.csv"
    try:
        v1, var1 = load(p1)
        v2, var2 = load(p2)
    except OSError as e:
        sys.exit(f"ERROR: {e} (run make run-v1 and make run-v2 first)")
    try:
        v3, var3 = load(p3)
    except OSError:
        v3, var3 = None, None
    print(f"v1: {p1}  [{var1}]\nv2: {p2}  [{var2}]")
    print(f"v3: {p3}  [{var3}]" if v3 is not None else f"v3: {p3} not found (make run-v3): v3 columns left out")
    common = lambda v: sorted(t for t in v.split("+") if t not in ("start-first", "push-first", "args-once", "default"))
    vars_ = [var1, var2] + ([var3] if v3 is not None else [])
    if any(common(v) != common(var1) for v in vars_):
        print("WARNING: the runs used different conditions (" +
              " vs ".join("+".join(common(v)) or "none" for v in vars_) + "): pass the same OH_ARGS to all")
    print()
    print("median / first in us (first = the first call of that size; median over the warm calls)")
    hdr = (f"{'buf size':>9} | {'v1 result':>9} {'v1 call':>9} {'v1 first':>9} | {'v2 result':>9} {'v2 first':>9} |"
           + (f" {'v3 result':>9} {'v3 first':>9} |" if v3 is not None else "")
           + f" {'start cost':>10} {'call cost':>10}" + (f" {'v2 - v3':>8}" if v3 is not None else "")
           + f" | {'v1 1st-med':>10} {'v2 1st-med':>10}" + (f" {'v3 1st-med':>10}" if v3 is not None else ""))
    print(hdr)
    print("-" * len(hdr))
    sizes = {b for (b, m) in v1 if m == "result"} & {b for (b, m) in v2 if m == "result"}
    if v3 is not None:
        sizes &= {b for (b, m) in v3 if m == "result"}
    sizes = sorted(sizes)
    worst1 = worst2 = worst3 = -math.inf
    for b in sizes:
        r1, c1, r2 = v1[(b, "result")], v1[(b, "call")], v2[(b, "result")]
        m1, f1, mc1 = num(r1, "median_us"), num(r1, "first_us"), num(c1, "median_us")
        m2, f2 = num(r2, "median_us"), num(r2, "first_us")
        worst1, worst2 = max(worst1, f1 - m1), max(worst2, f2 - m2)
        line = f"{label(b):>9} | {m1:9.2f} {mc1:9.2f} {f1:9.2f} | {m2:9.2f} {f2:9.2f} |"
        if v3 is not None:
            r3 = v3[(b, "result")]
            m3, f3 = num(r3, "median_us"), num(r3, "first_us")
            worst3 = max(worst3, f3 - m3)
            line += f" {m3:9.2f} {f3:9.2f} |"
        line += f" {m1 - m2:10.2f} {mc1 - m2:10.2f}"
        if v3 is not None:
            line += f" {m2 - m3:8.2f}"
        line += f" | {f1 - m1:10.2f} {f2 - m2:10.2f}"
        if v3 is not None:
            line += f" {f3 - m3:10.2f}"
        print(line)
    if (0, "call") in v1:
        z = v1[(0, "call")]
        print(f"\nv1 zero-byte call (args + ap_start .. ap_done + ap_continue, no data): median "
              f"{num(z, 'median_us'):.2f} us, first {num(z, 'first_us'):.2f} us")
    if sizes:
        print(f"\nlargest first-call excess over the warm median: v1 {worst1:.2f} us, v2 {worst2:.2f} us"
              + (f", v3 {worst3:.2f} us" if v3 is not None else ""))
        print("start cost > 0: launching through the control registers costs that much per call;"
              " ~0: the start is hidden behind the data push.")
    else:
        print("no common sizes with a 'result' row in both files")


if __name__ == "__main__":
    main()
