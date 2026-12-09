#!/usr/bin/env python3
"""Compare the cold-call CSVs of start-overhead v1 (vadd_push, args + ap_start) and v2 (vadd_none, ap_ctrl_none) per size."""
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
    paths = sys.argv[1:3] or ["results/start_overhead_cold_v1.csv", "results/start_overhead_cold_v2.csv"]
    try:
        v1, v2 = load(paths[0]), load(paths[1])
    except OSError as e:
        sys.exit(f"ERROR: {e.filename} not found (make run-v1 run-v2)")
    print("cold call, us")
    hdr = f"{'input size':>10} | {'v1 push':>8} {'v1 result':>9} {'v1 call':>8} | {'v2 push':>8} {'v2 result':>9}" \
        + f" | {'start':>7} {'call':>7}"
    print(hdr + "\n" + "-" * len(hdr))
    for b in sorted({b for (b, m) in v1 if m == "result"} & {b for (b, m) in v2 if m == "result"}):
        r1, c1, r2 = v1[(b, "result")], v1[(b, "call")], v2[(b, "result")]
        print(f"{label(2 * b):>10} | {v1[(b, 'push')]:8.2f} {r1:9.2f} {c1:8.2f} | {v2[(b, 'push')]:8.2f} {r2:9.2f}"
              f" | {r1 - r2:7.2f} {c1 - r2:7.2f}")
    print("input size = in1 + in2 (each half of it; the CSVs keep bytes_per_buffer); v2 also pushes a 64 B header line")
    print("start = v1.result - v2.result (writing out / size + ap_start instead of one header line)")
    print("call  = v1.call - v2.result (start + ap_done read + ap_continue, before v1's next call)")


if __name__ == "__main__":
    main()
