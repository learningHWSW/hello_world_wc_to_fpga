# PCIE=gen3x16 (default): one Gen3 x16 link, XDMA on PCIE4CE4_X1Y0, GTY quads 224-227 (placed by the IP).
# Reference clock MGTREFCLK0_225.
set_property PACKAGE_PIN AR15 [get_ports {pcie_refclk_clk_p}]
set_property PACKAGE_PIN AR14 [get_ports {pcie_refclk_clk_n}]
create_clock -name pcie_refclk -period 10.000 [get_ports {pcie_refclk_clk_p}]
