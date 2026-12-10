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
| `src_push/` | kernels `vadd_push` (`push_kernels.cpp`) and `vadd_none` (v2); `tb/`: C-sim and RTL testbenches |
| `hls_ip.tcl`, `bd/wcbw_bd.tcl` | HLS IP export; block design + implementation |
| `rtl/` | hub and push window, from ProtoXL |
| `xdc/` | U55C pins; PCIe refclks per layout |
| `host/` | `wcbw_host` (bandwidth), `start_overhead_v1`, `start_overhead_v2` + `compare_overhead.py`, `wc_latency`, `wc_size`, `win_probe` |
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
Input sizes 8 KiB … 512 MiB (in1 + in2; 4 KiB … 256 MiB each), 20 timed runs each. CSV rows: `vadd` (whole round trip),
`vadd_wc` (CPU push only), `vadd_krnl` (push end .. `ap_done`).

At 512 MiB of input (256 MiB each): **5.25 GB/s** host→FPGA, 7.87 GB/s round trip. The limit is the PCIe block's posted-write credits,
not the CPU or the FPGA logic.

## Kernel-start overhead (three versions)
One bitstream (`make all-overhead`) holds all three kernels, so they share the same clocks and PCIe link.

| | v1 `vadd_push` (windows 0/1) | v2 `vadd_none` (windows 2/3) | v3 `vadd_pull` (no windows) |
|---|---|---|---|
| kernel | dataflow: add, burst-write `out` | the same code | the same, plus burst reads of `in1` / `in2` |
| control | `ap_ctrl_chain` | `ap_ctrl_none`: no registers, runs from reset | `ap_ctrl_chain` (BAR2 +0x20000) |
| per call | `out`, `size` + `ap_start` (timed), data; then `ap_done` + `ap_continue` | one header line {`size`, `out`} on in1, then the same data | `in1`, `in2`, `out`, `size` + `ap_start`; the kernel reads the inputs from host memory over the XDMA slave bridge (PCIe reads); then `ap_done` + `ap_continue` |

v1 / v2 have the CPU push the inputs (posted 64 B writes, ~5.3 GB/s on this card); v3 has the card pull them in
4 KiB reads, so it compares the two transfer directions at the same sizes.

Both detect the result the same way: the last word of `out` in host memory changes from a sentinel.
v2 can't keep `out` / `size` in registers: a free-running dataflow kernel reads its register arguments ahead, for up to
4 future runs, so a run could not be given its own size and address. The header line carries them with the data.

v2's header sits in front of in1 in host memory and goes out with it as one stream. Pushed on its own, it moves every
in1 line 64 B further into its window page than into its source page. The CPU's copy loop then mistakes its reads for
the BAR writes still queued (it compares only the offset within a 4 KiB page, "4K aliasing") and waits for each one:
v2's push fell to ~1.2 GB/s against v1's ~5.9. `make push-probe` measures this (sudo, ~1 s). Any buffer pushed into a
window should start at the same offset within its 4 KiB page as its window slot.

**Cold calls only.** Only the first call of a process is cold, so each measured call runs in its own fresh
process: one call per input size (128 B … 2 MiB: in1 + in2, 64 B … 1 MiB each), checked, one number per metric. Metrics are µs from the start of the
call: `push`, `result`; v1 also has `start`, `done`, `call`; v3 has `start`, `result`, `done`, `call`.
CSVs: `results/start_overhead_cold_v{1,2,3}.csv`, one row
per size. The compare table shows each push rate (GB/s), `start` = v1 result − v2 result and `call` = v1 call − v2 result.
```
make program-overhead && make run-overhead    # v1 + v2 + v3 + compare tables (v1 vs v2, v1 push vs v3 pull)
```
v2 can't be reset from the host. A run that dies in the middle of a job leaves `/run/wcbw_v2_busy` behind, and later
runs refuse to send anything (the kernel would take their header as data of the old job). Reload with
`make program-overhead`, which also removes the marker.
Earlier warm-loop results of v1 (first call + 1000 warm calls) are in `results/start_overhead_v1*.csv`.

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
| carries | in1 windows (0, 2), control, results | in2 windows (1, 3) |

`wcbw_host` pushes in1 and in2 from two threads, one per link. Host programs detect the layout and add
`_gen4x8x4` to CSV names. Link B is not yet tested on the card. Set the BIOS back to x16 for normal XRT use.
```
make all PCIE=gen4x8x4 && make program PCIE=gen4x8x4 && make run PCIE=gen4x8x4
```
