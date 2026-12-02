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
fails), `RUN_ARGS="-m 64 -n 50 --chunk 8192"`, `OUT=<dir>`.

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
