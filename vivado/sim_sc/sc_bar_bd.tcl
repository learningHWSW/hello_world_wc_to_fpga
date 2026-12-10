# Standalone copy of the overhead design's sc_bar SmartConnect (1 SI, 2 MI, 250 / 200 MHz), interface settings as
# Vivado derived them in the real design (build/vivado_overhead/.../wcbw_sc_bar_0.xci). For sim_sc/tb_sc_bar.sv.
set top [file normalize [file dirname [info script]]/..]
set build $top/build/sim_sc_bar
create_project -force sc_bar_sim $build -part xcu55c-fsvh2892-2L-e
create_bd_design scb
create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 sc_bar
set_property -dict [list CONFIG.NUM_SI 1 CONFIG.NUM_MI 2 CONFIG.NUM_CLKS 2] [get_bd_cells sc_bar]
create_bd_port -dir I -type clk -freq_hz 250000000 aclk
create_bd_port -dir I -type clk -freq_hz 200000000 aclk_win
create_bd_port -dir I -type rst aresetn
create_bd_intf_port -mode Slave  -vlnv xilinx.com:interface:aximm_rtl:1.0 S00_AXI
create_bd_intf_port -mode Master -vlnv xilinx.com:interface:aximm_rtl:1.0 M00_AXI
create_bd_intf_port -mode Master -vlnv xilinx.com:interface:aximm_rtl:1.0 M01_AXI
set_property -dict [list CONFIG.DATA_WIDTH 512 CONFIG.PROTOCOL AXI4 CONFIG.ID_WIDTH 4 CONFIG.ADDR_WIDTH 64 CONFIG.AWUSER_WIDTH 0 CONFIG.ARUSER_WIDTH 0 CONFIG.WUSER_WIDTH 0 CONFIG.RUSER_WIDTH 0 CONFIG.BUSER_WIDTH 0 CONFIG.READ_WRITE_MODE READ_WRITE CONFIG.HAS_BURST 0 CONFIG.HAS_LOCK 1 CONFIG.HAS_PROT 1 CONFIG.HAS_CACHE 1 CONFIG.HAS_QOS 0 CONFIG.HAS_REGION 0 CONFIG.HAS_WSTRB 1 CONFIG.HAS_BRESP 1 CONFIG.HAS_RRESP 1 CONFIG.SUPPORTS_NARROW_BURST 0 CONFIG.NUM_READ_OUTSTANDING 32 CONFIG.NUM_WRITE_OUTSTANDING 32 ] [get_bd_intf_ports S00_AXI]
# the master ports' settable fields (ID / USER widths are derived by Vivado)
set_property -dict [list CONFIG.DATA_WIDTH 512 CONFIG.PROTOCOL AXI4 CONFIG.ADDR_WIDTH 64 CONFIG.READ_WRITE_MODE READ_WRITE CONFIG.HAS_BURST 1 CONFIG.HAS_LOCK 1 CONFIG.HAS_PROT 1 CONFIG.HAS_CACHE 1 CONFIG.HAS_QOS 1 CONFIG.HAS_REGION 0 CONFIG.HAS_WSTRB 1 CONFIG.HAS_BRESP 1 CONFIG.HAS_RRESP 1 CONFIG.NUM_READ_OUTSTANDING 32 CONFIG.NUM_WRITE_OUTSTANDING 32] [get_bd_intf_ports M00_AXI]
set_property -dict [list CONFIG.DATA_WIDTH 512 CONFIG.PROTOCOL AXI4 CONFIG.ADDR_WIDTH 64 CONFIG.READ_WRITE_MODE READ_WRITE CONFIG.HAS_BURST 1 CONFIG.HAS_LOCK 1 CONFIG.HAS_PROT 1 CONFIG.HAS_CACHE 1 CONFIG.HAS_QOS 1 CONFIG.HAS_REGION 0 CONFIG.HAS_WSTRB 1 CONFIG.HAS_BRESP 1 CONFIG.HAS_RRESP 1 CONFIG.NUM_READ_OUTSTANDING 32 CONFIG.NUM_WRITE_OUTSTANDING 32] [get_bd_intf_ports M01_AXI]
set_property CONFIG.ASSOCIATED_BUSIF {S00_AXI:M01_AXI} [get_bd_ports aclk]
set_property CONFIG.ASSOCIATED_BUSIF {M00_AXI} [get_bd_ports aclk_win]
set_property CONFIG.ASSOCIATED_RESET {aresetn} [get_bd_ports aclk]
set_property CONFIG.ASSOCIATED_RESET {aresetn} [get_bd_ports aclk_win]
connect_bd_intf_net [get_bd_intf_ports S00_AXI] [get_bd_intf_pins sc_bar/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins sc_bar/M00_AXI] [get_bd_intf_ports M00_AXI]
connect_bd_intf_net [get_bd_intf_pins sc_bar/M01_AXI] [get_bd_intf_ports M01_AXI]
connect_bd_net [get_bd_ports aclk] [get_bd_pins sc_bar/aclk]
connect_bd_net [get_bd_ports aclk_win] [get_bd_pins sc_bar/aclk1]
connect_bd_net [get_bd_ports aresetn] [get_bd_pins sc_bar/aresetn]
assign_bd_address -target_address_space [get_bd_addr_spaces S00_AXI] [get_bd_addr_segs M00_AXI/Reg] -offset 0x0 -range 16M
assign_bd_address -target_address_space [get_bd_addr_spaces S00_AXI] [get_bd_addr_segs M01_AXI/Reg] -offset 0x0000004000000000 -range 1M
validate_bd_design
foreach i {S00_AXI M00_AXI M01_AXI} {
    foreach p {DATA_WIDTH ID_WIDTH HAS_BURST NUM_WRITE_OUTSTANDING FREQ_HZ} {
        puts "SC $i $p = [get_property CONFIG.$p [get_bd_intf_pins sc_bar/$i]]"
    }
}
save_bd_design
make_wrapper -files [get_files scb.bd] -top
add_files -norecurse [glob $build/sc_bar_sim.gen/sources_1/bd/scb/hdl/scb_wrapper.v]
set_property top scb_wrapper [current_fileset]
generate_target simulation [get_files scb.bd]
puts "SC_BD_OK"
