# Alveo U55C pins: copied from ProtoXL/protoxl/push/xdc/u55c_push.xdc (read from the U55C shell checkpoint).

# PCIe x16 (PCIE4CE4_X1Y0, GTY X1Y0..X1Y15 are placed by the XDMA IP); reference clock and PERST#
set_property PACKAGE_PIN AR15 [get_ports {pcie_refclk_clk_p}]
set_property PACKAGE_PIN AR14 [get_ports {pcie_refclk_clk_n}]
create_clock -name pcie_refclk -period 10.000 [get_ports {pcie_refclk_clk_p}]
set_property PACKAGE_PIN BF41 [get_ports pcie_perstn]
set_property IOSTANDARD LVCMOS18 [get_ports pcie_perstn]
set_property PULLUP true [get_ports pcie_perstn]
set_false_path -from [get_ports pcie_perstn]

# 100 MHz free-running board clock -> push windows + push kernels (200 MHz), CMS (50 MHz)
set_property PACKAGE_PIN BK43 [get_ports {sysclk_100_clk_p}]
set_property PACKAGE_PIN BK44 [get_ports {sysclk_100_clk_n}]
set_property IOSTANDARD LVDS [get_ports {sysclk_100_clk_p}]
set_property IOSTANDARD LVDS [get_ports {sysclk_100_clk_n}]
create_clock -name sysclk_100 -period 10.000 [get_ports {sysclk_100_clk_p}]

# HBM catastrophic-temperature output to the satellite controller (must be driven)
set_property PACKAGE_PIN BE45 [get_ports hbm_cattrip]
set_property IOSTANDARD LVCMOS18 [get_ports hbm_cattrip]
set_property PULLDOWN true [get_ports hbm_cattrip]

# Card management (CMS) <-> satellite controller
set_property PACKAGE_PIN BJ42 [get_ports satellite_uart_rxd]
set_property PACKAGE_PIN BH42 [get_ports satellite_uart_txd]
set_property IOSTANDARD LVCMOS18 [get_ports {satellite_uart_rxd satellite_uart_txd}]
set_property PACKAGE_PIN BE46 [get_ports {satellite_gpio[0]}]
set_property PACKAGE_PIN BH46 [get_ports {satellite_gpio[1]}]
set_property PACKAGE_PIN BF45 [get_ports {satellite_gpio[2]}]
set_property PACKAGE_PIN BF46 [get_ports {satellite_gpio[3]}]
set_property IOSTANDARD LVCMOS18 [get_ports {satellite_gpio[*]}]

# Configuration: same settings as the U55C shell (SPIx4 flash, 1.8 V), so the image can also be flashed.
set_property CONFIG_VOLTAGE 1.8 [current_design]
set_property CONFIG_MODE SPIx4 [current_design]
set_property BITSTREAM.CONFIG.CONFIGFALLBACK Enable [current_design]
set_property BITSTREAM.CONFIG.CONFIGRATE 72.9 [current_design]
set_property BITSTREAM.CONFIG.EXTMASTERCCLK_EN disable [current_design]
set_property BITSTREAM.CONFIG.SPI_32BIT_ADDR Yes [current_design]
set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4 [current_design]
set_property BITSTREAM.CONFIG.SPI_FALL_EDGE YES [current_design]
set_property BITSTREAM.CONFIG.UNUSEDPIN Pullup [current_design]
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
