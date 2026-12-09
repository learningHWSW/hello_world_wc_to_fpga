#!/usr/bin/env python3
"""Compare the cold-call CSVs of start-overhead v1 / v2 / v3 per size."""
import csv
import sys


def load(path):
    with open(path, newline="") as f:
        rows = {}
        for r in csv.DictReader(f):
            for k, v in r.items():
                if k.endswith("_us"):
                    rows[(int(r["bytes_per_buffer"]), k[:-3])] = float(v)
        return rows


def label(b):
    return f"{b >> 20} MiB" if b >= 1 << 20 else f"{b >> 10} KiB" if b >= 1024 else f"{b} B"


def main():
    paths = sys.argv[1:4] or [f"results/start_overhead_cold_v{v}.csv" for v in (1, 2, 3)]
    runs = []
    for p in paths:
        try:
            runs.append(load(p))
        except OSError:
            runs.append(None)
            print(f"{p} not found: its columns are left out")
    v1, v2, v3 = (runs + [None] * 3)[:3]
    if v1 is None or v2 is None:
        sys.exit("ERROR: need v1 and v2 (make run-v1 run-v2)")
    print("cold call, us")
    hdr = f"{'buf size':>9} | {'v1 result':>9} {'v1 call':>8} {'v2 result':>9}" + (f" {'v3 result':>9}" if v3 else "") \
        + f" | {'start cost':>10} {'call cost':>9}" + (f" {'v2 - v3':>8}" if v3 else "")
    print(hdr + "\n" + "-" * len(hdr))
    for b in sorted({b for (b, m) in v1 if m == "result"} & {b for (b, m) in v2 if m == "result"}):
        r1, c1, r2 = v1[(b, "result")], v1[(b, "call")], v2[(b, "result")]
        line = f"{label(b):>9} | {r1:9.2f} {c1:8.2f} {r2:9.2f}"
        if v3:
            r3 = v3.get((b, "result"), float("nan"))
            line += f" {r3:9.2f}"
        line += f" | {r1 - r2:10.2f} {c1 - r2:9.2f}" + (f" {r2 - r3:8.2f}" if v3 else "")
        print(line)
    print("start cost = v1.result - v2.result (launching with args + ap_start); call cost = v1.call - v2.result")


if __name__ == "__main__":
    main()
