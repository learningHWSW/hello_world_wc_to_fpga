# vivado/: vadd_push — CPU write-combining pushes through a BAR (Vivado flow, no HBM)

The CPU sends vadd's two input vectors to the FPGA with **write-combining (WC) stores** into a PCIe BAR. The
writes go straight into the kernel as AXI-Streams (no device memory on the input side). The result goes back to
host memory through XDMA's AXI slave bridge.

```
CPU --WC 64 B lines--> BAR0 (16 MB, prefetchable) --XDMA M_AXI_B--> sc_bar (250->200 MHz) --> hub
     hub --2 MB window 0--> push window ppw_0 --AXIS--> vadd_push.in1
     hub --2 MB window 1--> push window ppw_1 --AXIS--> vadd_push.in2       vadd_push.out --> sc_host --> S_AXI_B --> host DDR
CPU --UC--> BAR2 (1 MB) --> vadd_push s_axi_control (+0x30000): start / ap_done;  CMS (+0x40000)
```

| Path | What |
|---|---|
| `src_push/push_kernels.cpp` | `vadd_push`: AXIS inputs `in1`/`in2` (512-bit lines), add, `out` to host memory (m_axi). Dataflow, II = 1 |
| `src_push/tb/tb_push.cpp` | HLS C-simulation testbench for `vadd_push` |
| `hls_ip.tcl` | Vitis HLS: export `vadd_push` as Vivado IP (`-flow_target vitis` interfaces, 300 MHz target) |
| `bd/wcbw_bd.tcl` | block design + implementation: XDMA AXI-Bridge (Gen3 x16, ID 10ee:9f30), hub, 2 push windows, `vadd_push`, CMS |
| `rtl/` | `pir_bypass_hub.v`, `pir_push_window.v`, `pir_push_window_bd.v`, copied unchanged from ProtoXL |
| `xdc/u55c_wcbw.xdc` | U55C pins (PCIe, clocks, CMS, CATTRIP), from the ProtoXL design |
| `host/wcbw_host.cpp` | host program: maps the BARs, checks WC, pushes, measures, checks results |
| `hw/bringup.sh`, `hw/program_jtag.tcl`, `hw/restore.sh` | load the bitstream over JTAG / give the card back to XRT |
| `src_push/vadd_persist.cpp`, `src_push/tb/tb_persist.cpp` | start-overhead test, version 2 kernel (started once, jobs in-band) + C-sim |
| `src_push/vadd_free.cpp`, `src_push/tb/tb_free.cpp` | start-overhead test, version 3 kernel (`ap_ctrl_none`, free-running) + C-sim |
| `src_push/tb/*_rtl.sv`, `src_push/tb/rtl_tb_*.svh` | RTL testbenches of the three kernels |
| `host/start_overhead_v1.cpp`, `host/start_overhead_v2.cpp`, `host/start_overhead_v3.cpp`, `host/overhead_common.h` | start-overhead test hosts (see below) |
| `host/compare_overhead.py` | v1 / v2 / v3 table from the CSVs |
| `host/wc_latency.cpp` | WC write -> FPGA latency (push window in discard mode, LINES_IN polled) |
| `Makefile` | the whole flow (`make` prints help) |

The **push windows** are ProtoXL's `pir_push_window`. Each owns a 2 MB slice of BAR0, receives the CPU's lines
in any order, reorders them by address (512-line reorder buffer + 512-line FIFO) and streams them in order to the
kernel. Spilling to HBM is off (`SPILL_LOG` = 0): a full window holds the CPU off (backpressure).
The **hub** is ProtoXL's `pir_bypass_hub`. It routes each BAR0 write to its window by address bits [23:21]. A
SmartConnect 1→N was not used because it serializes every switch between windows (~167 ns each, measured in
ProtoXL). Since `vadd_push` consumes in1 and in2 in lockstep, the host interleaves them in `--chunk` pieces
(default 4 KB).

## Is it really write-combining?
No driver binds (10ee:9f30). BAR0 is mapped from user space through `/sys/bus/pci/devices/<bdf>/resource0_wc`.
In the Linux 5.15 source, `pci_mmap_resource_wc` sets `pgprot_writecombine`. The file exists only for a
prefetchable BAR, which BAR0 is. **But** `io_remap_pfn_range` -> `track_pfn_remap` -> `reserve_pfn_range(strict=0)`
silently adopts any memory type already reserved for that range. So the host checks rather than trusting the
request: while BAR0 is mapped it reads `/sys/kernel/debug/x86/pat_memtype_list` and refuses to run unless BAR0's
entry says `write-combining`.

## Build and run
```
make all          # HLS (~2 min) + bitstream (hours) + host        -> build/bitstreams/wcbw_vadd_push.bit
make status       # check: TIMING WNS >= 0 and WHS >= 0
make program      # sudo: JTAG load, enable memory + bus master, BAR / hugepage / PAT checks
                  #   BAR0 not placed -> sudo reboot, then: make program BRINGUP_ARGS=--no-program
make run          # sudo: measure -> results/pcie_bw_vivado_vadd_push.csv
make restore      # sudo: card back to XRT
make clean        # host binary, logs, .Xil scratch
make cleanall     # clean + all of build/ (including the bitstream); results/ is kept
```
Options: `KERNEL_MHZ=300` (kernel at 300 MHz, the Vitis kernel clock), `WIN_MHZ=175` (window clock, if timing
fails). The host programs take no options: sizes, iterations, CPU and the output directory (`results/`) are fixed
in the source.

## Measurement
Sizes 4 KiB × 4 … 256 MiB per buffer. Each size gets 1 checked run, 3 warm-ups and 20 timed runs; 50 zero-byte
runs give the launch overhead. Median / min / mean. One timed run is:
`write args + ap_start -> push in1/in2 (WC, interleaved) -> one sfence -> poll ap_done -> ap_continue`

| CSV row | Meaning |
|---|---|
| `vadd` | whole round trip: 3N bytes (2N host→FPGA, N FPGA→host) |
| `vadd_wc` | CPU push phase only: start of the push .. `sfence` returned (2N bytes) |
| `vadd_krnl` | `sfence` .. `ap_done` (drain) |

After the sweep the host checks each window's `ERRORS` = 0 and `LINES_OUT` = lines pushed, and that every result
was `in1 + in2`. It then prints `TEST PASSED`.

Measured (2026-12-01, `wcbw_vadd_push.bit`, 256 MiB per buffer, `results/pcie_bw_vivado_vadd_push.csv`):
WC push 5.25 GB/s host→FPGA, vadd round trip 7.87 GB/s total (5.25 in + 2.62 out). The earlier build that also
held the slave-bridge kernels gave 5.27 / 7.90 GB/s. The limit is the PCIe hard block's posted-header credits
(32 × 64 B per credit round trip), not the CPU or the FPGA logic.

## Kernel-start overhead test (three versions)
Does this flow have a **first-execution / launch overhead**, as XRT has? Three versions answer it on the same
bitstream, `build/bitstreams/wcbw_overhead.bit` (`WCBW_DESIGN=overhead`: the design above plus `vadd_persist` on
push windows 2 / 3, control at BAR2 +0x20000, and `vadd_free` on push windows 4 / 5, no control interface). So all
versions use the same clocks, PCIe path and data path.

| | Version 1: `host/start_overhead_v1` | Version 2: `host/start_overhead_v2` | Version 3: `host/start_overhead_v3` |
|---|---|---|---|
| kernel | `vadd_push` (windows 0 / 1) | `vadd_persist` (`src_push/vadd_persist.cpp`, windows 2 / 3) | `vadd_free` (`src_push/vadd_free.cpp`, windows 4 / 5) |
| control | `ap_ctrl_chain` | `ap_ctrl_chain` | **`ap_ctrl_none`**: no `s_axi_control`, no registers |
| launch | **every call**: args + `ap_start` over BAR2, then `ap_done` poll + `ap_continue` | `ap_start` **once**; the kernel loops and waits on its input stream | **never**: runs from reset, the body (one job) repeats by itself |
| per call | args, ap_start, WC push in1 / in2 | WC push of a 64 B header line (`lines`) + in1 / in2 | same as v2; the header also carries the out address |
| result | last word of `out` in host memory changes from a sentinel | same | same |
| end | — | STOP header: the kernel raises `ap_done`; `jobs_done` must equal the jobs sent | STAT header before and after: the kernel writes {magic, jobs since reset} to host memory; the difference must equal the jobs sent |

All push their data with WC stores into BAR0 exactly as `wcbw_host` does, and detect the result the same way.
So the versions differ only in how a call is launched. `vadd_free` cannot be stopped or reset from the host:
if `start_overhead_v3` is killed with SIGKILL in the middle of a job, the next run finds no STAT answer and asks
for `make program-overhead` (Ctrl-C is safe: the current call finishes first). Each size gets **one first call (no warm-up)** and
`-n` warm calls. Every output is checked against in1 + in2.

Columns: `first`, then min / median / mean / p99 / max over the warm calls, all in µs from the start of the call.

| metric | v1 | v2, v3 |
|---|---|---|
| `start` | args + `ap_start` written | — |
| `push` | inputs pushed + `sfence` | header + inputs pushed + `sfence` |
| `result` | output visible in host memory | output visible in host memory (= the whole call) |
| `done` / `call` | `ap_done` seen / `ap_continue` written (kernel ready again) | — |

`make compare` (`host/compare_overhead.py`) prints, per size:
- **start cost** = v1.result − v2.result: what launching through the control registers adds to the latency.
- **call cost** = v1.call − v2.result: what a full v1 call adds before the next call can start.
- **v2 − v3** (when `start_overhead_v3*.csv` exists): v2.result − v3.result, what remains of having a control
  interface at all. Both do the same work per call, so expect ~0.
- **first − median**, for each version: the first-execution overhead.

```
make all-overhead        # HLS IPs (vadd_push + vadd_persist + vadd_free) + bitstream (hours) + 3 host programs
make status-overhead     # WNS >= 0, WHS >= 0
make program-overhead    # sudo: load wcbw_overhead.bit (same bring-up as make program)
make run-overhead        # sudo: run-v1 + run-v2 + run-v3 -> results/start_overhead_v{1,2,3}.csv, then compare
make restore
```
Fixed settings (`overhead_common.h`): sizes 64 B .. 1 MiB per buffer (v1 also a zero-byte call), 1000 warm calls
per size, pinned to the last CPU local to the card. `make csim` runs the C-simulation of all three kernels.

## WC write -> FPGA latency: `host/wc_latency`
Works with any of the bitstreams, and no new build is needed. It puts one push window in discard mode (`CTRL` bit 1),
where lines are reordered and counted in `LINES_IN`, then dropped. Per call it times with `rdtsc`:
- `read`: one MMIO read of `LINES_IN` alone (the PCIe read round trip)
- `push`: the WC stores + `sfence` (CPU side only)
- `seen`: from the first store until `LINES_IN` counts every pushed line (spin-reading it)
- `one-way` = `seen` − `read`/2

The host has no clock on the card, so `one-way` assumes that the read's way back takes half its round trip.
The program also prints how many reads each call needed. If the first read after the push usually sees the lines,
`seen` is close to write latency + read return; more reads add up to one read round trip of error.
```
make program                       # any bitstream (wcbw_vadd_push.bit or wcbw_overhead.bit)
make wc-latency                    # -> results/wc_latency.csv (sizes 64 B .. 4 KiB, window 0 = link A)
make restore
```

## Two Gen4 links: `PCIE=gen4x8x4`
One Gen3 x16 link reaches only about 5.25 GB/s for WC pushes (posted-write credits, see above). A Gen4 x8 link has the
same raw bandwidth, so it helps only together with a second link. Each link has its own PCIe block and its own
credits. With the slot **bifurcated x8 / x4 / x4 in the BIOS**, `PCIE=gen4x8x4` builds two XDMA bridges:

| | link A | link B |
|---|---|---|
| PCIe | Gen4 x8, edge lanes 0-7 | Gen4 x4, edge lanes 8-11 |
| FPGA | `PCIE4C_X1Y1`, GTY quads 227 / 226, refclk MGTREFCLK0_227 (AL15) | `PCIE4C_X1Y0`, GTY quad 225, refclk MGTREFCLK0_225 (AR15) |
| ID | 10ee:**9f48** | 10ee:**9f44** |
| AXI | 512-bit @ 250 MHz | 256-bit @ 250 MHz (SmartConnect -> 512-bit window clock) |
| carries | BAR0: in1 windows (0, 2, 4); BAR2: control; S_AXI_B: results to host memory | BAR0: in2 windows (1, 3, 5) |

The two links share PERST# (BF41). Edge lanes 12-15 (the host's third x4 port) stay unused. Link A's pins and block come
from `hello_world_own_pcie_subsystem` (gen4x8, ProtoXL link A, hardware-tested). Link B's quad and refclk follow the
same lane order, and its refclk is the one the Gen3 x16 build uses. Link B has not yet been tested on the card.

Each link has its own hub (`hub`, `hub_b`). Window p keeps offset p × 2 MB in the BAR0 of the link that carries it.
A full window therefore holds back only its own link. `wcbw_host` then pushes from two CPU threads: in1 over
link A, in2 over link B. The
start-overhead tests push from one thread. All host programs detect the layout from the device IDs, and their CSVs
get the suffix `_gen4x8x4`.
```
make all PCIE=gen4x8x4             # -> build/bitstreams/wcbw_vadd_push_gen4x8x4.bit  (overhead: make all-overhead PCIE=...)
make status PCIE=gen4x8x4
make program PCIE=gen4x8x4         # link B missing / BAR not placed -> sudo reboot (warm), then
                                   #   make program PCIE=gen4x8x4 BRINGUP_ARGS=--no-program
make run PCIE=gen4x8x4             # -> results/pcie_bw_vivado_vadd_push_gen4x8x4.csv
make restore
```
While the slot is bifurcated, the stock XRT shell (Gen3 x16) trains at x8 only. Set the BIOS back to x16 for normal
XRT use of the card.
