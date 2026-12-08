# hello_world_wc_to_fpga

Vector add on an AMD Alveo **U55C**. The CPU sends the inputs to the FPGA with **write-combining (WC) stores into
a PCIe BAR**, instead of the usual DMA. The result returns to host memory over the XDMA slave bridge.
It's a plain Vivado flow with no XRT and no driver: XRT can't map a device buffer as WC.

```
CPU --WC stores--> BAR0 --> push windows --AXIS--> vadd_push --m_axi--> host memory
```

| host→FPGA (256 MiB per buffer) | GB/s |
|---|---|
| Slave-bridge DMA (kernel reads host memory) | 11.50 |
| **WC push through BAR0** (this project) | **5.25** |

## Requirements
U55C with a JTAG cable, Ubuntu (Linux 5.15, x86-64), Vivado + Vitis HLS 2023.2, `sudo`, `iommu=pt`.

## Quick start
```
cd vivado
make all && make program && make run && make restore
```
See [`vivado/README.md`](vivado/README.md) for the kernel-start overhead test, WC latency and the two-link Gen4 build.

## Credits and license
Based on the Xilinx Vitis `hello_world` example. `vivado/rtl/` and the bring-up scripts come from ProtoXL.
Apache License 2.0, see [`LICENSE`](LICENSE).
