#!/usr/bin/env python3
"""Compare the cold-call CSVs of start-overhead v1 (vadd_push, args + ap_start), v2 (vadd_none, ap_ctrl_none) and,
if present, v3 (vadd_pull: the kernel reads in1 / in2 from host memory) per size."""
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
    paths = sys.argv[1:4] or ["results/start_overhead_cold_v1.csv", "results/start_overhead_cold_v2.csv",
                              "results/start_overhead_cold_v3.csv"]
    try:
        v1, v2 = load(paths[0]), load(paths[1])
    except OSError as e:
        sys.exit(f"ERROR: {e.filename} not found (make run-v1 run-v2)")
    try:
        v3 = load(paths[2]) if len(paths) > 2 else None
    except OSError:
        v3 = None
    print("cold call, us (GB/s: push rate)")
    hdr = f"{'input size':>10} | {'v1 push':>8} {'GB/s':>5} {'v1 result':>9} {'v1 call':>8} | {'v2 push':>8} {'GB/s':>5}" \
        + f" {'v2 result':>9} | {'start':>7} {'call':>7}"
    print(hdr + "\n" + "-" * len(hdr))
    for b in sorted({b for (b, m) in v1 if m == "result"} & {b for (b, m) in v2 if m == "result"}):
        p1, r1, c1 = v1[(b, "push")], v1[(b, "result")], v1[(b, "call")]
        p2, r2 = v2[(b, "push")], v2[(b, "result")]
        g1 = 2 * b / (p1 - v1[(b, "start")]) / 1e3   # bytes / us / 1000 = GB/s (1 GB = 1e9 B)
        g2 = (2 * b + 64) / p2 / 1e3
        print(f"{label(2 * b):>10} | {p1:8.2f} {g1:5.2f} {r1:9.2f} {c1:8.2f} | {p2:8.2f} {g2:5.2f} {r2:9.2f}"
              f" | {r1 - r2:7.2f} {c1 - r2:7.2f}")
    print("input size = in1 + in2 (each half of it; the CSVs keep bytes_per_buffer); v2 also pushes a 64 B header line")
    print("GB/s  = bytes pushed / push time, 1 GB = 1e9 B: v1 (in1 + in2) / (push - start), the register writes taken off;")
    print("        v2 (in1 + in2 + header) / push. Only meaningful from a few KiB up: small sizes are latency")
    print("start = v1.result - v2.result (writing out / size + ap_start instead of one header line)")
    print("call  = v1.call - v2.result (start + ap_done read + ap_continue, before v1's next call)")
    if v3 is None:
        print("(no v3 results: make run-v3)")
        return

    print("\nCPU push (v1) vs card pull (v3), cold call, us")
    hdr = f"{'input size':>10} | {'v1 push':>8} {'GB/s':>5} {'v1 result':>9} {'v1 call':>8} | {'v3 start':>8}" \
        + f" {'v3 result':>9} {'GB/s':>5} {'v3 call':>8} | {'result':>7} {'call':>7}"
    print(hdr + "\n" + "-" * len(hdr))
    for b in sorted({b for (b, m) in v1 if m == "result"} & {b for (b, m) in v3 if m == "result"}):
        p1, r1, c1 = v1[(b, "push")], v1[(b, "result")], v1[(b, "call")]
        s3, r3, c3 = v3[(b, "start")], v3[(b, "result")], v3[(b, "call")]
        g1 = 2 * b / (p1 - v1[(b, "start")]) / 1e3
        g3 = 2 * b / (r3 - s3) / 1e3
        print(f"{label(2 * b):>10} | {p1:8.2f} {g1:5.2f} {r1:9.2f} {c1:8.2f} | {s3:8.2f} {r3:9.2f} {g3:5.2f} {c3:8.2f}"
              f" | {r1 - r3:7.2f} {c1 - c3:7.2f}")
    print("v3 GB/s = (in1 + in2) / (result - start): from ap_start to the last result word, so it includes the kernel")
    print("          start and the PCIe read round trip (latency at small sizes, the read rate at large ones)")
    print("result / call = v1 - v3 (positive: v3 finishes earlier)")


if __name__ == "__main__":
    main()
