# PCIE=gen4x8x4: the edge connector bifurcated x8 / x4 / x4 by the host (BIOS); two links on this card:
#   link A  Gen4 x8  edge lanes 0-7  = GTY quads 227, 226 (lane 0 on quad 227), XDMA on PCIE4CE4_X1Y1 (clock region X7Y3)
#   link B  Gen4 x4  edge lanes 8-11 = GTY quad 225,                            XDMA on PCIE4CE4_X1Y0 (clock region X7Y0)
#   (edge lanes 12-15 = quad 224: unused, the host's third x4 port sees no device)
# Link A as hello_world_own_pcie_subsystem's gen4x8 (ProtoXL link A, hardware-tested): reference clock MGTREFCLK0_227.
# Link B: reference clock MGTREFCLK0_225, the clock the Gen3 x16 build uses (local to quad 225).
set_property PACKAGE_PIN AL15 [get_ports {pcie_refclk_clk_p}]
set_property PACKAGE_PIN AL14 [get_ports {pcie_refclk_clk_n}]
create_clock -name pcie_refclk -period 10.000 [get_ports {pcie_refclk_clk_p}]
set_property PACKAGE_PIN AR15 [get_ports {pcie_refclk_b_clk_p}]
set_property PACKAGE_PIN AR14 [get_ports {pcie_refclk_b_clk_n}]
create_clock -name pcie_refclk_b -period 10.000 [get_ports {pcie_refclk_b_clk_p}]
