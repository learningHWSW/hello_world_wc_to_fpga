# vivado/: vadd_push — CPU write-combining pushes through a BAR (Vivado flow)

The CPU writes vadd's two inputs into a PCIe BAR with **write-combining (WC) stores**. They stream straight into
the kernel. The result goes back to host memory through XDMA's slave bridge.

```
CPU --WC 64 B lines--> BAR0 --XDMA--> hub --> push window 0 --AXIS--> vadd_push.in1
                                          --> push window 1 --AXIS--> vadd_push.in2
vadd_push.out --m_axi--> XDMA S_AXI_B --> host memory
CPU --uncached--> BAR2 --> vadd_push control (+0x30000), CMS (+0x40000)
```

| Path | What |
|---|---|
| `src_push/` | kernels `vadd_push` (`push_kernels.cpp`), `vadd_persist`, `vadd_free`; `tb/`: C-sim and RTL testbenches |
| `hls_ip.tcl`, `bd/wcbw_bd.tcl` | HLS IP export; block design + implementation |
| `rtl/` | hub and push window, from ProtoXL |
| `xdc/` | U55C pins; PCIe refclks per layout |
| `host/` | `wcbw_host` (bandwidth), `start_overhead_v1/v2/v3` + `compare_overhead.py`, `wc_latency`, `wc_size` |
| `hw/` | bring-up over JTAG, give the card back to XRT |

**Push window:** each owns 2 MB of BAR0. It reorders lines that arrive out of order, then streams them to the kernel
in order. A full window stalls the CPU. **Hub:** routes each write to its window by address bits [23:21].
**WC check:** BAR0 is mapped through sysfs `resource0_wc`. The host still checks
`/sys/kernel/debug/x86/pat_memtype_list` and refuses to run unless BAR0 is really `write-combining`.

## Build and run
```
make all          # HLS + bitstream (hours) + host
make status       # timing: WNS >= 0, WHS >= 0
make program      # sudo: load over JTAG   (BAR0 not placed -> reboot, then BRINGUP_ARGS=--no-program)
make run          # sudo: bandwidth -> results/pcie_bw_vivado_vadd_push.csv
make restore      # sudo: card back to XRT
```
`make` prints all targets. Build options: `KERNEL_MHZ=300`, `WIN_MHZ=175`, `PCIE=gen4x8x4`. The host programs
take no options: their settings are fixed in the source, and CSVs go to `results/`.

## Bandwidth (`wcbw_host`)
Sizes 4 KiB … 256 MiB per buffer, 20 timed runs each. CSV rows: `vadd` (whole round trip),
`vadd_wc` (CPU push only), `vadd_krnl` (push end .. `ap_done`).

At 256 MiB: **5.25 GB/s** host→FPGA, 7.87 GB/s round trip. The limit is the PCIe block's posted-write credits,
not the CPU or the FPGA logic.

## Kernel-start overhead (three versions)
One bitstream (`make all-overhead`) holds three kernels, so all versions share the same clocks and PCIe path.

| | v1 `vadd_push` | v2 `vadd_persist` | v3 `vadd_free` |
|---|---|---|---|
| control | `ap_ctrl_chain` | `ap_ctrl_chain` | `ap_ctrl_none` (no registers) |
| launch | args + `ap_start` (timed), then `ap_done` + `ap_continue` | `ap_start` before the call (untimed), job = header line + data | never: runs from reset, job = header line + data |
| end check | `ap_done` | STOP → `jobs_done` = 1 | STAT → job counter + 1 |

All three detect the result the same way: the last word of `out` in host memory changes from a sentinel.

**Cold calls only.** Only the first call of a process is cold, so every measured call runs in its own fresh
process. Each program runs itself again 50 times per size (64 B … 1 MiB), and each child makes one call, checks it
and reports. Metrics are µs from the start of the call: `push`, `result`; v1 also has `start`, `done`, `call`.
CSVs: `results/start_overhead_cold_v{1,2,3}.csv` (min / median / mean / p99 / max over the 50 runs).
- v2 starts its kernel in each child (untimed), then stops it after the job.
- v3 runs one STAT check first. Each child ends with a STAT, so every job is counted, and the next child knows the
  kernel is idle before it sends data.
```
make program-overhead && make run-overhead    # all three + compare table (start cost, call cost, v2 - v3)
```
v3 can't be reset from the host: if it is killed mid-job, reload with `make program-overhead`.
Earlier warm-loop results (first call + 1000 warm calls) are in `results/start_overhead_v{1,2,3}*.csv`.

## WC write → FPGA latency (`wc_latency`)
Works with any bitstream. Push window 0 is put in discard mode. Each call times a single `LINES_IN` read (`read`),
the WC push (`push`), and the push until `LINES_IN` counts every line (`seen`). `one-way` = `seen` − `read`/2,
which assumes the read's way back takes half its round trip.
```
make program && make wc-latency               # -> results/wc_latency.csv
```

## Two Gen4 links (`PCIE=gen4x8x4`)
One link is capped by its credits, so a second link (its own credits) is the way to more bandwidth. With the slot
bifurcated x8 / x4 / x4 in the BIOS:

| | link A (10ee:9f48) | link B (10ee:9f44) |
|---|---|---|
| PCIe | Gen4 x8, lanes 0-7 | Gen4 x4, lanes 8-11 |
| carries | in1 windows (0, 2, 4), control, results | in2 windows (1, 3, 5) |

`wcbw_host` pushes in1 and in2 from two threads, one per link. Host programs detect the layout and add
`_gen4x8x4` to CSV names. Link B is not yet tested on the card. Set the BIOS back to x16 for normal XRT use.
```
make all PCIE=gen4x8x4 && make program PCIE=gen4x8x4 && make run PCIE=gen4x8x4
```
