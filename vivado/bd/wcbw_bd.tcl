# Vivado block design for vadd_push: CPU write-combining pushes through BAR0 straight into the kernel.
#
#   vivado -mode batch -source bd/wcbw_bd.tcl -tclargs validate|bitstream [jobs] [win_mhz]
#   (normally through the Makefile: make bd / make bitstream; make bd-overhead / make bitstream-overhead)
#
# env WCBW_DESIGN: vadd_push (default) -> wcbw_vadd_push.bit, the design below.
#                  overhead            -> wcbw_overhead.bit, the kernel-start overhead test: the same design PLUS
#   vadd_none (src_push/vadd_none.cpp, version 2: vadd_push with ap_ctrl_none, free-running, no control interface;
#   out / size arrive in a header line) on push windows 2 / 3:
#   hub --> push window 2 --AXIS--> vadd_none.in1,  push window 3 --AXIS--> vadd_none.in2,
#   vadd_none.out --> sc_host (2nd slave) --> S_AXI_B; nothing in BAR2.
#   vadd_push (version 1: args + ap_start per call) and vadd_none (version 2) then share every clock and path.
#   Also vadd_pull (src_push/vadd_pull.cpp, version 3): vadd_push with in1 / in2 read from host memory by the kernel
#   (m_axi gmem0 / gmem1 -> sc_host -> S_AXI_B, PCIe reads) instead of pushed by the CPU; control in BAR2 +0x20000.
#
# env WCBW_PCIE: gen3x16  (default) one Gen3 x16 link, as described below.
#                gen4x8x4 the host bifurcates the slot x8 / x4 / x4 (BIOS); two Gen4 links, two XDMA bridges:
#   link A  Gen4 x8  edge lanes 0-7  (GTY quads 227 / 226, PCIE4C_X1Y1), 10ee:9f48, 512-bit @ 250 MHz:
#           BAR0 -> sc_bar -> hub   -> the in1 windows (0 = vadd_push.in1, 2 = vadd_none.in1)
#           BAR2 -> control (kernels, CMS);  S_AXI_B <- kernel results to host memory
#   link B  Gen4 x4  edge lanes 8-11 (GTY quad 225, PCIE4C_X1Y0), 10ee:9f44, 256-bit @ 250 MHz:
#           BAR0 -> sc_bar_b (clock + width conversion) -> hub_b -> the in2 windows (1 = vadd_push.in2, 3 = vadd_none.in2)
#   Window p keeps its offset p * 2 MB, in the BAR0 of the link that carries it. Each link has its own hub, so a full
#   window holds back only its own link. Bitstream name gets the suffix _gen4x8x4.
#
#   CPU --WC 64 B lines--> BAR0 --XDMA M_AXI_B--> sc_bar --> pir_bypass_hub --> push window 0 --AXIS--> vadd_push.in1
#                                                                          \--> push window 1 --AXIS--> vadd_push.in2
#   vadd_push.out --m_axi--> sc_host --> XDMA S_AXI_B --> host memory (slave bridge)
#   CPU --UC--> BAR2 --> vadd_push s_axi_control (start / ap_done), CMS
#
# PCIe: XDMA 4.1 AXI-Bridge mode, Gen3 x16, 512-bit @ 250 MHz, ID 10ee:9f30 (no driver; host maps sysfs BAR files).
#   BAR0 (64-bit, prefetchable, 16 MB) -> M_AXI_B @ AXI 0x0 -> hub: window p at p * 2 MB (0 = in1, 1 = in2)
#        within a window: data 0x00_0000..0x0F_FFFF (line n of the stream at (n % 16384) * 64), registers 0x10_1000
#   BAR2 (64-bit, 1 MB)                -> M_AXI_B @ AXI 0x40_0000_0000: vadd_pull +0x20000 (overhead design),
#                                         vadd_push +0x30000, CMS +0x40000
#   S_AXI_B  AXI 0x1000_0000_0000 + 1 TB -> PCIe address (AXI - 0x1000_0000_0000): host memory (iommu=pt)
#
# Clocks: XDMA axi_aclk 250 MHz (bridge, SmartConnects); clk_win (default 200 MHz) for hub, windows and vadd_push
# (one 64 B line per cycle = 12.8 GB/s per stream, above what Gen3 x16 carries); clk_50 for CMS.
# Optional KERNEL_MHZ (env WCBW_KERNEL_MHZ, e.g. 300 = the Vitis U55C kernel clock): vadd_push on its own clock,
# each window reaching it through an AXI-Stream clock converter.
# No HBM is used (CATTRIP held low). Window spilling is off (SPILL_LOG resets to 0): on-chip buffering only.
set here  [file normalize [file dirname [info script]]]
set top   [file normalize $here/..]
set mode  [expr {[llength $argv] > 0 ? [lindex $argv 0] : "validate"}]
set jobs  [expr {[llength $argv] > 1 ? [lindex $argv 1] : 4}]
if {$jobs > 4} { set jobs 4 }          ;# shared server: at most 4 jobs / threads
set_param general.maxThreads $jobs
set win_mhz [expr {[llength $argv] > 2 ? [lindex $argv 2] : 200}]
set kmhz [expr {[info exists ::env(WCBW_KERNEL_MHZ)] ? $::env(WCBW_KERNEL_MHZ) : ""}]
set KCLK [expr {$kmhz ne ""}]
set part  xcu55c-fsvh2892-2L-e
set design [expr {[info exists ::env(WCBW_DESIGN)] && $::env(WCBW_DESIGN) ne "" ? $::env(WCBW_DESIGN) : "vadd_push"}]
if {$design ni {vadd_push overhead}} { puts "ERROR: WCBW_DESIGN must be vadd_push or overhead, not $design"; exit 1 }
set OH [expr {$design eq "overhead"}]
set pcie [expr {[info exists ::env(WCBW_PCIE)] && $::env(WCBW_PCIE) ne "" ? $::env(WCBW_PCIE) : "gen3x16"}]
if {$pcie ni {gen3x16 gen4x8x4}} { puts "ERROR: WCBW_PCIE must be gen3x16 or gen4x8x4, not $pcie"; exit 1 }
set G4 [expr {$pcie eq "gen4x8x4"}]
set bitname wcbw_$design[expr {$G4 ? "_$pcie" : ""}]
set build [expr {[info exists ::env(WCBW_VIVADO_DIR)] ? $::env(WCBW_VIVADO_DIR) : "$top/build/vivado_$design[expr {$G4 ? "_$pcie" : ""}]"}]
puts "DESIGN $design PCIE $pcie -> $bitname.bit"
set KBASE 0x0000004000000000            ;# BAR2 -> AXI: kernel control
set HOSTB 0x0000100000000000            ;# S_AXI_B window base (host memory)

create_project -force wcbw $build -part $part
set repos [list $top/build/hls_vadd_push/sol/impl/ip]
if {$OH} { lappend repos $top/build/hls_vadd_none/sol/impl/ip $top/build/hls_vadd_pull/sol/impl/ip }
set_property ip_repo_paths $repos [current_project]
update_ip_catalog
add_files -norecurse [list $top/rtl/pir_push_window.v $top/rtl/pir_push_window_bd.v $top/rtl/pir_bypass_hub.v]
add_files -fileset constrs_1 -norecurse [list $top/xdc/u55c_wcbw.xdc $top/xdc/u55c_pcie_$pcie.xdc]
update_compile_order -fileset sources_1
create_bd_design wcbw

proc pin  {p} { return [get_bd_pins $p] }
proc ipin {p} { return [get_bd_intf_pins $p] }

# ------------------------------------------------------------------ external ports
create_bd_intf_port -mode Slave  -vlnv xilinx.com:interface:diff_clock_rtl:1.0 pcie_refclk
set_property CONFIG.FREQ_HZ 100000000 [get_bd_intf_ports pcie_refclk]
create_bd_intf_port -mode Master -vlnv xilinx.com:interface:pcie_7x_mgt_rtl:1.0 pcie_mgt
if {$G4} {
    create_bd_intf_port -mode Slave  -vlnv xilinx.com:interface:diff_clock_rtl:1.0 pcie_refclk_b
    set_property CONFIG.FREQ_HZ 100000000 [get_bd_intf_ports pcie_refclk_b]
    create_bd_intf_port -mode Master -vlnv xilinx.com:interface:pcie_7x_mgt_rtl:1.0 pcie_mgt_b
}
create_bd_port -dir I -type rst pcie_perstn
set_property CONFIG.POLARITY ACTIVE_LOW [get_bd_ports pcie_perstn]
create_bd_intf_port -mode Slave  -vlnv xilinx.com:interface:diff_clock_rtl:1.0 sysclk_100
set_property CONFIG.FREQ_HZ 100000000 [get_bd_intf_ports sysclk_100]
create_bd_port -dir O hbm_cattrip
create_bd_intf_port -mode Master -vlnv xilinx.com:interface:uart_rtl:1.0 satellite_uart
create_bd_port -dir I -from 3 -to 0 satellite_gpio

# ------------------------------------------------------------------ PCIe: XDMA, AXI-Bridge mode
create_bd_cell -type ip -vlnv xilinx.com:ip:util_ds_buf refclk_buf
set_property CONFIG.C_BUF_TYPE IBUFDSGTE [get_bd_cells refclk_buf]
connect_bd_intf_net [get_bd_intf_ports pcie_refclk] [ipin refclk_buf/CLK_IN_D]

# XDMA link settings, in this order (found by probing the BD cell, Vivado 2023.2): width, then speed (Gen4 is offered
# only once the width allows it), then block + en_gt_selection + select_quad in ONE set_property: setting
# en_gt_selection or select_quad on its own silently resets pcie_blk_locn to PCIE4C_X1Y0.
# xdma_check runs again after the remaining XDMA properties are set, so nothing can undo the link silently.
proc xdma_link {cell blk width speed {quad ""}} {
    set c [get_bd_cells $cell]
    set_property -dict [list CONFIG.mode_selection Advanced CONFIG.functional_mode AXI_Bridge] $c
    set_property CONFIG.pl_link_cap_max_link_width $width $c
    set_property CONFIG.pl_link_cap_max_link_speed $speed $c
    if {$quad ne ""} {
        set_property -dict [list CONFIG.pcie_blk_locn $blk CONFIG.en_gt_selection true CONFIG.select_quad $quad] $c
    } else {
        set_property CONFIG.pcie_blk_locn $blk $c
    }
    xdma_check $cell $blk $width $speed $quad
}
proc xdma_check {cell blk width speed {quad ""}} {
    set c [get_bd_cells $cell]
    set want [list pcie_blk_locn $blk pl_link_cap_max_link_width $width pl_link_cap_max_link_speed $speed]
    if {$quad ne ""} { lappend want select_quad $quad en_gt_selection true }
    foreach {k v} $want {
        if {[get_property CONFIG.$k $c] ne $v} { puts "ERROR: $cell $k = [get_property CONFIG.$k $c], wanted $v"; exit 1 }
    }
}
# M_AXI_B (BAR0/BAR2 writes -> AXI) may have 32 writes outstanding instead of the default 8. Each CPU line is one
# 64 B write, so 8 in flight over the ~100 ns write-response round trip (SmartConnect clock crossing + hub) capped
# the push at ~5.3 GB/s, the same from 1, 2 or 4 CPU cores (push_probe Table 4).
set M_AXIB_WRITES 32
# S_AXI_B's outstanding reads (c_s_axi_num_read) are fixed at 8 while the AXI slave interface is enabled (xdma 4.1
# GUI): vadd_pull (v3) reads its inputs through it, 8 x 4 KiB bursts in flight = 32 KiB, ~16 GB/s at a 2 us read
# round trip, above a Gen3 x16 link
create_bd_cell -type ip -vlnv xilinx.com:ip:xdma:4.1 xdma_0
if {$G4} { xdma_link xdma_0 PCIE4C_X1Y1 X8 16.0_GT/s GTY_Quad_227 } else { xdma_link xdma_0 PCIE4C_X1Y0 X16 8.0_GT/s }
set_property -dict [list \
    CONFIG.axi_data_width 512_bit CONFIG.axisten_freq 250 \
    CONFIG.pf0_device_id [expr {$G4 ? "9F48" : "9F30"}] \
    CONFIG.axi_addr_width 64 \
    CONFIG.pf0_bar0_64bit true CONFIG.pf0_bar0_prefetchable true CONFIG.pf0_bar0_scale Megabytes CONFIG.pf0_bar0_size 16 \
    CONFIG.pf0_bar2_enabled true CONFIG.pf0_bar2_64bit true CONFIG.pf0_bar2_prefetchable false \
    CONFIG.pf0_bar2_scale Megabytes CONFIG.pf0_bar2_size 1 \
    CONFIG.pciebar2axibar_0 0x0000000000000000 CONFIG.pciebar2axibar_2 $KBASE \
    CONFIG.axibar_num 1 CONFIG.axibar_0 $HOSTB CONFIG.axibar_highaddr_0 0x000010FFFFFFFFFF \
    CONFIG.axibar2pciebar_0 0x0000000000000000 \
    CONFIG.c_m_axi_num_write $M_AXIB_WRITES \
] [get_bd_cells xdma_0]
set XQ {functional_mode pcie_blk_locn select_quad pl_link_cap_max_link_width pl_link_cap_max_link_speed axi_data_width
        axisten_freq pf0_device_id pf0_bar0_size pf0_bar0_scale pf0_bar0_prefetchable pf0_bar2_enabled pf0_bar2_size
        pciebar2axibar_0 pciebar2axibar_2 axibar_0 axibar_highaddr_0 axibar2pciebar_0 c_m_axi_num_write c_s_axi_num_read}
if {$G4} { xdma_check xdma_0 PCIE4C_X1Y1 X8 16.0_GT/s GTY_Quad_227 } else { xdma_check xdma_0 PCIE4C_X1Y0 X16 8.0_GT/s }
foreach q $XQ { puts "XDMA xdma_0 $q = [get_property CONFIG.$q [get_bd_cells xdma_0]]" }
if {[get_property CONFIG.c_m_axi_num_write [get_bd_cells xdma_0]] != $M_AXIB_WRITES} {
    puts "ERROR: xdma_0 c_m_axi_num_write did not take $M_AXIB_WRITES"; exit 1
}

puts "XDMA xdma_0 M_AXI_B NUM_WRITE_OUTSTANDING = [get_property CONFIG.NUM_WRITE_OUTSTANDING [get_bd_intf_pins xdma_0/M_AXI_B]]"
connect_bd_net [pin refclk_buf/IBUF_OUT]      [pin xdma_0/sys_clk_gt]
connect_bd_net [pin refclk_buf/IBUF_DS_ODIV2] [pin xdma_0/sys_clk]
connect_bd_net [get_bd_ports pcie_perstn]     [pin xdma_0/sys_rst_n]
connect_bd_intf_net [ipin xdma_0/pcie_mgt] [get_bd_intf_ports pcie_mgt]
create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 zero1
set_property -dict [list CONFIG.CONST_VAL 0 CONFIG.CONST_WIDTH 1] [get_bd_cells zero1]
if {[llength [pin xdma_0/usr_irq_req]]} { connect_bd_net [pin zero1/dout] [pin xdma_0/usr_irq_req] }
if {$G4} {   # link B: Gen4 x4, BAR0 only (push windows for in2); its S_AXI_B stays unused (results go over link A)
    create_bd_cell -type ip -vlnv xilinx.com:ip:util_ds_buf refclk_buf_b
    set_property CONFIG.C_BUF_TYPE IBUFDSGTE [get_bd_cells refclk_buf_b]
    connect_bd_intf_net [get_bd_intf_ports pcie_refclk_b] [ipin refclk_buf_b/CLK_IN_D]
    create_bd_cell -type ip -vlnv xilinx.com:ip:xdma:4.1 xdma_1
    xdma_link xdma_1 PCIE4C_X1Y0 X4 16.0_GT/s GTY_Quad_225
    set_property -dict [list \
        CONFIG.axi_data_width 256_bit CONFIG.axisten_freq 250 \
        CONFIG.pf0_device_id 9F44 \
        CONFIG.axi_addr_width 64 \
        CONFIG.pf0_bar0_64bit true CONFIG.pf0_bar0_prefetchable true CONFIG.pf0_bar0_scale Megabytes CONFIG.pf0_bar0_size 16 \
        CONFIG.pf0_bar2_enabled false \
        CONFIG.pciebar2axibar_0 0x0000000000000000 \
        CONFIG.axibar_num 1 CONFIG.axibar_0 $HOSTB CONFIG.axibar_highaddr_0 0x000010FFFFFFFFFF \
        CONFIG.axibar2pciebar_0 0x0000000000000000 \
        CONFIG.c_m_axi_num_write $M_AXIB_WRITES \
    ] [get_bd_cells xdma_1]
    xdma_check xdma_1 PCIE4C_X1Y0 X4 16.0_GT/s GTY_Quad_225
    foreach q $XQ { puts "XDMA xdma_1 $q = [get_property CONFIG.$q [get_bd_cells xdma_1]]" }
    connect_bd_net [pin refclk_buf_b/IBUF_OUT]      [pin xdma_1/sys_clk_gt]
    connect_bd_net [pin refclk_buf_b/IBUF_DS_ODIV2] [pin xdma_1/sys_clk]
    connect_bd_net [get_bd_ports pcie_perstn]       [pin xdma_1/sys_rst_n]
    connect_bd_intf_net [ipin xdma_1/pcie_mgt] [get_bd_intf_ports pcie_mgt_b]
    if {[llength [pin xdma_1/usr_irq_req]]} { connect_bd_net [pin zero1/dout] [pin xdma_1/usr_irq_req] }
}

# ------------------------------------------------------------------ clocks / resets
set CLK_X [pin xdma_0/axi_aclk]
create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 clkgen
set_property -dict [list \
    CONFIG.PRIM_SOURCE Differential_clock_capable_pin CONFIG.PRIM_IN_FREQ 100 \
    CONFIG.CLKOUT2_USED true CONFIG.NUM_OUT_CLKS 2 \
    CONFIG.CLKOUT1_REQUESTED_OUT_FREQ $win_mhz CONFIG.CLKOUT2_REQUESTED_OUT_FREQ 50 CONFIG.USE_RESET false \
    CONFIG.CLK_OUT1_PORT clk_win CONFIG.CLK_OUT2_PORT clk_50 \
] [get_bd_cells clkgen]
if {$KCLK} {
    set_property -dict [list CONFIG.CLKOUT3_USED true CONFIG.NUM_OUT_CLKS 3 \
        CONFIG.CLKOUT3_REQUESTED_OUT_FREQ $kmhz CONFIG.CLK_OUT3_PORT clk_kernel] [get_bd_cells clkgen]
}
connect_bd_intf_net [get_bd_intf_ports sysclk_100] [ipin clkgen/CLK_IN1_D]
foreach c [expr {$KCLK ? {clk_win clk_50 clk_kernel} : {clk_win clk_50}}] { puts "CLK $c = [get_property CONFIG.FREQ_HZ [pin clkgen/$c]]" }

create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_x
connect_bd_net $CLK_X [pin rst_x/slowest_sync_clk]
connect_bd_net [pin xdma_0/axi_aresetn] [pin rst_x/ext_reset_in]
# window / kernel logic restarts with the PCIe link (XDMA reset); CMS with PERST# only
create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_win
connect_bd_net [pin clkgen/clk_win] [pin rst_win/slowest_sync_clk]
connect_bd_net [pin clkgen/locked] [pin rst_win/dcm_locked]
connect_bd_net [pin xdma_0/axi_aresetn] [pin rst_win/ext_reset_in]
create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_50
connect_bd_net [pin clkgen/clk_50] [pin rst_50/slowest_sync_clk]
connect_bd_net [pin clkgen/locked] [pin rst_50/dcm_locked]
connect_bd_net [get_bd_ports pcie_perstn] [pin rst_50/ext_reset_in]
set RST_X [pin rst_x/peripheral_aresetn]
set CLK_W [pin clkgen/clk_win]
set RST_W [pin rst_win/peripheral_aresetn]
if {$KCLK} {
    create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_k
    connect_bd_net [pin clkgen/clk_kernel] [pin rst_k/slowest_sync_clk]
    connect_bd_net [pin clkgen/locked] [pin rst_k/dcm_locked]
    connect_bd_net [pin xdma_0/axi_aresetn] [pin rst_k/ext_reset_in]
    set CLK_K [pin clkgen/clk_kernel]; set RST_K [pin rst_k/peripheral_aresetn]
} else {
    set CLK_K $CLK_W; set RST_K $RST_W
}

# ------------------------------------------------------------------ board: no HBM used; CATTRIP held low, CMS
connect_bd_net [pin zero1/dout] [get_bd_ports hbm_cattrip]
create_bd_cell -type ip -vlnv xilinx.com:ip:cms_subsystem:4.0 cms
connect_bd_net [pin clkgen/clk_50] [pin cms/aclk_ctrl]
connect_bd_net [pin rst_50/peripheral_aresetn] [pin cms/aresetn_ctrl]
connect_bd_net [pin zero1/dout] [pin cms/interrupt_hbm_cattrip]
foreach t {hbm_temp_1 hbm_temp_2} {
    if {[llength [pin cms/$t]]} {
        set w [expr {[get_property LEFT [pin cms/$t]] - [get_property RIGHT [pin cms/$t]] + 1}]
        create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 zero_$t
        set_property -dict [list CONFIG.CONST_VAL 0 CONFIG.CONST_WIDTH $w] [get_bd_cells zero_$t]
        connect_bd_net [pin zero_$t/dout] [pin cms/$t]
    }
}
connect_bd_intf_net [ipin cms/satellite_uart] [get_bd_intf_ports satellite_uart]
connect_bd_net [get_bd_ports satellite_gpio] [pin cms/satellite_gpio]

# ------------------------------------------------------------------ kernel
create_bd_cell -type ip -vlnv wcbw.org:hls:vadd_push:1.0 vadd_push_0
connect_bd_net $CLK_K [pin vadd_push_0/ap_clk]
connect_bd_net $RST_K [pin vadd_push_0/ap_rst_n]
if {$OH} {   # ap_ctrl_none: clock + reset only; it starts running when ap_rst_n is released
    create_bd_cell -type ip -vlnv wcbw.org:hls:vadd_none:1.0 vadd_none_0
    connect_bd_net $CLK_K [pin vadd_none_0/ap_clk]
    connect_bd_net $RST_K [pin vadd_none_0/ap_rst_n]
}
if {$OH} {   # version 3: ap_ctrl_chain like vadd_push, inputs read from host memory
    create_bd_cell -type ip -vlnv wcbw.org:hls:vadd_pull:1.0 vadd_pull_0
    connect_bd_net $CLK_K [pin vadd_pull_0/ap_clk]
    connect_bd_net $RST_K [pin vadd_pull_0/ap_rst_n]
}
# the kernels this bitstream has (published with it, like the push windows: the host never touches a missing one)
set KERNELS [expr {$OH ? {vadd_push vadd_none vadd_pull} : {vadd_push}}]

# SmartConnect helper: name, #SI, #MI, list of extra clocks; aclk / aresetn = XDMA xdma (link A unless given)
proc sc {name nsi nmi {extra {}} {xdma xdma_0} {rst rst_x}} {
    create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 $name
    set_property -dict [list CONFIG.NUM_SI $nsi CONFIG.NUM_MI $nmi CONFIG.NUM_CLKS [expr {1 + [llength $extra]}]] [get_bd_cells $name]
    connect_bd_net [get_bd_pins $xdma/axi_aclk] [get_bd_pins $name/aclk]
    set i 1
    foreach c $extra { connect_bd_net $c [get_bd_pins $name/aclk$i]; incr i }
    connect_bd_net [get_bd_pins $rst/interconnect_aresetn] [get_bd_pins $name/aresetn]
}

# M_AXI_B: MI0 -> push path (BAR0), MI1 -> control (BAR2). The push path then only crosses the clock into
# pir_bypass_hub, a single slave for all windows: no SmartConnect switch between windows (a SmartConnect 1 -> N
# serializes every switch, ~167 ns each, measured in the reference push design).
sc sc_bar 1 2 [list $CLK_W]
connect_bd_intf_net [ipin xdma_0/M_AXI_B] [ipin sc_bar/S00_AXI]
create_bd_cell -type module -reference pir_bypass_hub hub
connect_bd_net $CLK_W [pin hub/aclk]
connect_bd_net $RST_W [pin hub/aresetn]
connect_bd_intf_net [ipin sc_bar/M00_AXI] [ipin hub/s_axi]
if {$G4} {   # link B: its own clock / reset domain, its own hub (in2 windows); 256 -> 512 bit and 250 -> win MHz
    create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_xb
    connect_bd_net [pin xdma_1/axi_aclk] [pin rst_xb/slowest_sync_clk]
    connect_bd_net [pin xdma_1/axi_aresetn] [pin rst_xb/ext_reset_in]
    sc sc_bar_b 1 1 [list $CLK_W] xdma_1 rst_xb
    connect_bd_intf_net [ipin xdma_1/M_AXI_B] [ipin sc_bar_b/S00_AXI]
    create_bd_cell -type module -reference pir_bypass_hub hub_b
    connect_bd_net $CLK_W [pin hub_b/aclk]
    connect_bd_net $RST_W [pin hub_b/aresetn]
    connect_bd_intf_net [ipin sc_bar_b/M00_AXI] [ipin hub_b/s_axi]
}

sc sc_ctrl 1 [expr {$OH ? 3 : 2}] [list $CLK_K [pin clkgen/clk_50]]
connect_bd_intf_net [ipin sc_bar/M01_AXI] [ipin sc_ctrl/S00_AXI]
connect_bd_intf_net [ipin sc_ctrl/M00_AXI] [ipin vadd_push_0/s_axi_control]
connect_bd_intf_net [ipin sc_ctrl/M01_AXI] [ipin cms/s_axi_ctrl]
if {$OH} { connect_bd_intf_net [ipin sc_ctrl/M02_AXI] [ipin vadd_pull_0/s_axi_control] }

# push windows (spilling off: SPILL_LOG resets to 0 -> on-chip only, backpressure to the CPU when full)
# {window, kernel input, hub}: with two links the in2 windows hang off link B's hub
set HUB2 [expr {$G4 ? "hub_b" : "hub"}]
set WINS [list 0 vadd_push_0/in1 hub  1 vadd_push_0/in2 $HUB2]
if {$OH} { lappend WINS 2 vadd_none_0/in1 hub  3 vadd_none_0/in2 $HUB2 }
foreach {p dst h} $WINS {
    set w ppw_$p
    create_bd_cell -type module -reference pir_push_window_bd $w
    connect_bd_net $CLK_W [pin $w/aclk]
    connect_bd_net $RST_W [pin $w/aresetn]
    connect_bd_intf_net [ipin $h/m${p}_axi] [ipin $w/s_axi]
    if {$KCLK} {   # window clock -> kernel clock
        set x axisx_$p
        create_bd_cell -type ip -vlnv xilinx.com:ip:axis_clock_converter:1.1 $x
        connect_bd_net $CLK_W [pin $x/s_axis_aclk]
        connect_bd_net $RST_W [pin $x/s_axis_aresetn]
        connect_bd_net $CLK_K [pin $x/m_axis_aclk]
        connect_bd_net $RST_K [pin $x/m_axis_aresetn]
        connect_bd_intf_net [ipin $w/m_axis] [ipin $x/S_AXIS]
        connect_bd_intf_net [ipin $x/M_AXIS] [ipin $dst]
    } else {
        connect_bd_intf_net [ipin $w/m_axis] [ipin $dst]
    }
}

# host memory side: vadd_push.out -> S_AXI_B (the SmartConnect crosses kernel clock -> XDMA clock);
# overhead design: also vadd_none.out
sc sc_host [expr {$OH ? 5 : 1}] 1 [list $CLK_K]
connect_bd_intf_net [ipin vadd_push_0/m_axi_gmem2] [ipin sc_host/S00_AXI]
if {$OH} {
    connect_bd_intf_net [ipin vadd_none_0/m_axi_gmem2] [ipin sc_host/S01_AXI]
    connect_bd_intf_net [ipin vadd_pull_0/m_axi_gmem0] [ipin sc_host/S02_AXI]   ;# in1 (reads)
    connect_bd_intf_net [ipin vadd_pull_0/m_axi_gmem1] [ipin sc_host/S03_AXI]   ;# in2 (reads)
    connect_bd_intf_net [ipin vadd_pull_0/m_axi_gmem2] [ipin sc_host/S04_AXI]   ;# out
}
connect_bd_intf_net [ipin sc_host/M00_AXI] [ipin xdma_0/S_AXI_B]

# ------------------------------------------------------------------ address map
set M_AXI_B [get_bd_addr_spaces xdma_0/M_AXI_B]
assign_bd_address -target_address_space $M_AXI_B [get_bd_addr_segs hub/s_axi/*] -offset 0x0 -range 16M
if {$G4} {
    assign_bd_address -target_address_space [get_bd_addr_spaces xdma_1/M_AXI_B] [get_bd_addr_segs hub_b/s_axi/*] \
        -offset 0x0 -range 16M
}
assign_bd_address -target_address_space $M_AXI_B [get_bd_addr_segs vadd_push_0/s_axi_control/*] \
    -offset [expr {$KBASE + 0x30000}] -range 64K
assign_bd_address -target_address_space $M_AXI_B [get_bd_addr_segs cms/s_axi_ctrl/*] -offset [expr {$KBASE + 0x40000}] -range 256K
# hub -> windows: each window sees its own 2 MB (only addr[20:0] is decoded inside the window)
foreach {p dst h} $WINS {
    assign_bd_address -target_address_space [get_bd_addr_spaces $h/m${p}_axi] [get_bd_addr_segs ppw_$p/s_axi/*] \
        -offset [expr {$p * 0x200000}] -range 2M
}
assign_bd_address -target_address_space [get_bd_addr_spaces vadd_push_0/Data_m_axi_gmem2] \
    [get_bd_addr_segs xdma_0/S_AXI_B/*] -offset $HOSTB -range 1T
if {$OH} {   # vadd_none: offset=off, the header's address is the bus address (HOSTB + host physical address)
    assign_bd_address -target_address_space [get_bd_addr_spaces vadd_none_0/Data_m_axi_gmem2] \
        [get_bd_addr_segs xdma_0/S_AXI_B/*] -offset $HOSTB -range 1T
    assign_bd_address -target_address_space $M_AXI_B [get_bd_addr_segs vadd_pull_0/s_axi_control/*] \
        -offset [expr {$KBASE + 0x20000}] -range 64K
    foreach g {gmem0 gmem1 gmem2} {
        assign_bd_address -target_address_space [get_bd_addr_spaces vadd_pull_0/Data_m_axi_$g] \
            [get_bd_addr_segs xdma_0/S_AXI_B/*] -offset $HOSTB -range 1T
    }
}

validate_bd_design
save_bd_design

set f [open $top/build/addr_map_$bitname.txt w]
foreach sp [get_bd_addr_spaces] {
    foreach s [get_bd_addr_segs -of_objects $sp] {
        set off [get_property OFFSET $s]
        if {$off eq ""} continue
        puts $f [format "%-36s %-48s %s %s" [get_property PATH $sp] [get_property NAME $s] $off [get_property RANGE $s]]
    }
}
close $f
puts "BD_OK: validated; address map in $top/build/addr_map_$bitname.txt"

if {$mode eq "bitstream"} {
    make_wrapper -files [get_files wcbw.bd] -top
    add_files -norecurse [glob $build/wcbw.gen/sources_1/bd/wcbw/hdl/wcbw_wrapper.v]
    set_property top wcbw_wrapper [current_fileset]
    set_property STEPS.PHYS_OPT_DESIGN.IS_ENABLED true [get_runs impl_1]
    set_property STEPS.PHYS_OPT_DESIGN.ARGS.DIRECTIVE AggressiveExplore [get_runs impl_1]
    set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.IS_ENABLED true [get_runs impl_1]
    set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.ARGS.DIRECTIVE AggressiveExplore [get_runs impl_1]
    launch_runs impl_1 -to_step write_bitstream -jobs $jobs
    wait_on_run impl_1
    set rl [open [get_property DIRECTORY [get_runs impl_1]]/runme.log]; set rlog [read $rl]; close $rl
    if {[regexp {Vivado 12-2285\] Cannot set LOC|AVAL-326\] Hard_block_must_have_LOC} $rlog m]} {
        puts "ERROR: implementation dropped a hard-block LOC ($m): bitstream not usable"
        exit 1
    }
    open_run impl_1
    report_timing_summary -file $top/build/timing_impl_$bitname.rpt
    report_utilization -file $top/build/utilization_impl_$bitname.rpt
    set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
    set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
    puts "TIMING: WNS $wns  WHS $whs"
    set bits [glob $build/wcbw.runs/impl_1/*.bit]
    file mkdir $top/build/bitstreams
    file copy -force [lindex $bits 0] $top/build/bitstreams/$bitname.bit
    # the push windows this bitstream has: bringup.sh publishes them, the host programs never touch any other
    # (the hub's unconnected ports never answer: one access to them wedges every BAR0 access until a reload)
    set ws {}
    foreach {p dst h} $WINS { lappend ws $p }
    set wf [open $top/build/bitstreams/$bitname.windows w]
    puts $wf [join [lsort -integer $ws] " "]
    close $wf
    set kf [open $top/build/bitstreams/$bitname.kernels w]
    puts $kf [join $KERNELS " "]
    close $kf
    puts "BITSTREAM_OK: $top/build/bitstreams/$bitname.bit"
}
