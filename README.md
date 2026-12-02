# hello_world_wc_to_fpga

Vector add on an AMD Alveo **U55C** where the CPU sends both input vectors to the FPGA with
**write-combining (WC) stores into a PCIe BAR**, instead of the usual DMA from host memory. The inputs
stream straight into the kernel (no device memory on the input side). The result goes back to host
memory through the XDMA slave bridge.

The starting point was the Vitis `hello_world` example (XRT, slave-bridge DMA). XRT cannot give a real
write-combining mapping of a device buffer, so this project uses a plain **Vivado flow** with no driver:
the host maps the BAR itself through sysfs and checks with the kernel that the mapping is really WC.

```
CPU --WC 64 B lines--> BAR0 (16 MB, prefetchable) --XDMA M_AXI_B--> hub --> push window 0 --AXIS--> vadd_push.in1
                                                                         --> push window 1 --AXIS--> vadd_push.in2
vadd_push.out --m_axi--> XDMA S_AXI_B --PCIe--> host memory
CPU --uncached--> BAR2 --> vadd_push control registers (start / done), CMS
```

## Results (256 MiB per buffer)

| Path | host→FPGA | FPGA→host | vadd round trip (total) |
|---|---|---|---|
| Slave-bridge DMA baseline (kernel reads host memory) | 11.50 GB/s | 5.75 GB/s | 17.25 GB/s |
| **WC push through BAR0** (this project) | **5.25 GB/s** | 2.62 GB/s | **7.87 GB/s** |

- WC pushes stop at about 5.3 GB/s. The limit is the PCIe hard block's posted-header flow-control credits
  (each 64 B WC line is one posted write), not the CPU or the FPGA logic: the FPGA path runs at up to
  12.8 GB/s.
- For small transfers the two paths are close: 4 KiB per buffer takes about 4.4 µs with WC and 4.6 µs
  with the slave bridge.

Data: [`vivado/results/`](vivado/results/). `pcie_bw_vivado_vadd_push.csv` is the vadd_push-only bitstream;
`pcie_bw_vivado_sb.csv` and `pcie_bw_vivado_wc.csv` are an earlier build that held both paths.

## How WC is verified
1. BAR0 is a 64-bit **prefetchable** BAR, so Linux creates `/sys/bus/pci/devices/<bdf>/resource0_wc`.
2. The host maps BAR0 through `resource0_wc`, which asks for a write-combining page attribute.
3. x86 can silently keep an older memory type for that range, so while BAR0 is mapped the host reads
   `/sys/kernel/debug/x86/pat_memtype_list` and **refuses to run** unless BAR0's entry says
   `write-combining`.
4. Data is written with 32 B non-temporal stores (`_mm256_stream_si256`), so each 64 B line leaves the
   CPU as one PCIe write, with one `sfence` per transfer.

## Repository layout

| Path | What |
|---|---|
| [`vivado/`](vivado/) | the whole flow; details in [`vivado/README.md`](vivado/README.md) |
| `vivado/src_push/` | `vadd_push` HLS kernel (AXI-Stream inputs) and its C-simulation testbench |
| `vivado/bd/wcbw_bd.tcl` | block design + implementation (XDMA AXI-Bridge Gen3 x16, hub, push windows, kernel, CMS) |
| `vivado/rtl/` | hub (`pir_bypass_hub`) and push window (`pir_push_window`) RTL, from ProtoXL |
| `vivado/host/wcbw_host.cpp` | host program: maps the BARs, checks WC, pushes, measures, checks the results |
| `vivado/hw/` | load the bitstream over JTAG / give the card back to XRT |
| `vivado/results/` | measured CSVs |

## Requirements
- Alveo U55C, Ubuntu with Linux 5.15 (x86-64), JTAG cable to the card
- Vivado and Vitis HLS 2023.2
- root (`sudo`) for loading the card and running the host program
- IOMMU in pass-through mode (`iommu=pt`), one free 1 GB hugepage (the bring-up script reserves it),
  debugfs mounted (for the PAT check)

## Quick start
```
cd vivado
make all          # HLS IP + bitstream (hours) + host program
make status       # timing must be WNS >= 0 and WHS >= 0
make program      # sudo: load the bitstream over JTAG and prepare the device
make run          # sudo: measure -> results/pcie_bw_vivado_vadd_push.csv, prints TEST PASSED
make restore      # sudo: give the card back to XRT
make cleanall     # remove build/ (including the bitstream); results/ is kept
```
`make` alone prints all targets and options.

## Credits
- Based on the Xilinx Vitis Accel Examples `hello_world` (Apache-2.0).
- `vivado/rtl/` (hub and push window) and the bring-up scripts come from the ProtoXL project.

## License
Apache License 2.0, see [`LICENSE`](LICENSE).
