# Vivado block design for vadd_push: CPU write-combining pushes through BAR0 straight into the kernel.
#
#   vivado -mode batch -source bd/wcbw_bd.tcl -tclargs validate|bitstream [jobs] [win_mhz]
#   (normally through the Makefile: make bd / make bitstream)
#
#   CPU --WC 64 B lines--> BAR0 --XDMA M_AXI_B--> sc_bar --> pir_bypass_hub --> push window 0 --AXIS--> vadd_push.in1
#                                                                          \--> push window 1 --AXIS--> vadd_push.in2
#   vadd_push.out --m_axi--> sc_host --> XDMA S_AXI_B --> host memory (slave bridge)
#   CPU --UC--> BAR2 --> vadd_push s_axi_control (start / ap_done), CMS
#
# PCIe: XDMA 4.1 AXI-Bridge mode, Gen3 x16, 512-bit @ 250 MHz, ID 10ee:9f30 (no driver; host maps sysfs BAR files).
#   BAR0 (64-bit, prefetchable, 16 MB) -> M_AXI_B @ AXI 0x0 -> hub: window p at p * 2 MB (0 = in1, 1 = in2)
#        within a window: data 0x00_0000..0x0F_FFFF (line n of the stream at (n % 16384) * 64), registers 0x10_1000
#   BAR2 (64-bit, 1 MB)                -> M_AXI_B @ AXI 0x40_0000_0000: vadd_push +0x30000, CMS +0x40000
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
set build [expr {[info exists ::env(WCBW_VIVADO_DIR)] ? $::env(WCBW_VIVADO_DIR) : "$top/build/vivado_vadd_push"}]
set bitname wcbw_vadd_push
set KBASE 0x0000004000000000            ;# BAR2 -> AXI: kernel control
set HOSTB 0x0000100000000000            ;# S_AXI_B window base (host memory)

create_project -force wcbw $build -part $part
set_property ip_repo_paths [list $top/build/hls_vadd_push/sol/impl/ip] [current_project]
update_ip_catalog
add_files -norecurse [list $top/rtl/pir_push_window.v $top/rtl/pir_push_window_bd.v $top/rtl/pir_bypass_hub.v]
add_files -fileset constrs_1 -norecurse $top/xdc/u55c_wcbw.xdc
update_compile_order -fileset sources_1
create_bd_design wcbw

proc pin  {p} { return [get_bd_pins $p] }
proc ipin {p} { return [get_bd_intf_pins $p] }

# ------------------------------------------------------------------ external ports
create_bd_intf_port -mode Slave  -vlnv xilinx.com:interface:diff_clock_rtl:1.0 pcie_refclk
set_property CONFIG.FREQ_HZ 100000000 [get_bd_intf_ports pcie_refclk]
create_bd_intf_port -mode Master -vlnv xilinx.com:interface:pcie_7x_mgt_rtl:1.0 pcie_mgt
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

create_bd_cell -type ip -vlnv xilinx.com:ip:xdma:4.1 xdma_0
set_property -dict [list \
    CONFIG.mode_selection Advanced CONFIG.functional_mode AXI_Bridge \
    CONFIG.pcie_blk_locn PCIE4C_X1Y0 \
    CONFIG.pl_link_cap_max_link_width X16 CONFIG.pl_link_cap_max_link_speed 8.0_GT/s \
    CONFIG.axi_data_width 512_bit CONFIG.axisten_freq 250 \
    CONFIG.pf0_device_id 9F30 \
    CONFIG.axi_addr_width 64 \
    CONFIG.pf0_bar0_64bit true CONFIG.pf0_bar0_prefetchable true CONFIG.pf0_bar0_scale Megabytes CONFIG.pf0_bar0_size 16 \
    CONFIG.pf0_bar2_enabled true CONFIG.pf0_bar2_64bit true CONFIG.pf0_bar2_prefetchable false \
    CONFIG.pf0_bar2_scale Megabytes CONFIG.pf0_bar2_size 1 \
    CONFIG.pciebar2axibar_0 0x0000000000000000 CONFIG.pciebar2axibar_2 $KBASE \
    CONFIG.axibar_num 1 CONFIG.axibar_0 $HOSTB CONFIG.axibar_highaddr_0 0x000010FFFFFFFFFF \
    CONFIG.axibar2pciebar_0 0x0000000000000000 \
] [get_bd_cells xdma_0]
foreach q {functional_mode pl_link_cap_max_link_width pl_link_cap_max_link_speed axi_data_width axisten_freq
           pf0_device_id pf0_bar0_size pf0_bar0_scale pf0_bar0_prefetchable pf0_bar2_size pciebar2axibar_0
           pciebar2axibar_2 axibar_0 axibar_highaddr_0 axibar2pciebar_0} {
    puts "XDMA $q = [get_property CONFIG.$q [get_bd_cells xdma_0]]"
}
connect_bd_net [pin refclk_buf/IBUF_OUT]      [pin xdma_0/sys_clk_gt]
connect_bd_net [pin refclk_buf/IBUF_DS_ODIV2] [pin xdma_0/sys_clk]
connect_bd_net [get_bd_ports pcie_perstn]     [pin xdma_0/sys_rst_n]
connect_bd_intf_net [ipin xdma_0/pcie_mgt] [get_bd_intf_ports pcie_mgt]
create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 zero1
set_property -dict [list CONFIG.CONST_VAL 0 CONFIG.CONST_WIDTH 1] [get_bd_cells zero1]
if {[llength [pin xdma_0/usr_irq_req]]} { connect_bd_net [pin zero1/dout] [pin xdma_0/usr_irq_req] }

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

# SmartConnect helper: name, #SI, #MI, list of extra clocks (aclk = XDMA clock)
proc sc {name nsi nmi {extra {}}} {
    create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 $name
    set_property -dict [list CONFIG.NUM_SI $nsi CONFIG.NUM_MI $nmi CONFIG.NUM_CLKS [expr {1 + [llength $extra]}]] [get_bd_cells $name]
    connect_bd_net [get_bd_pins xdma_0/axi_aclk] [get_bd_pins $name/aclk]
    set i 1
    foreach c $extra { connect_bd_net $c [get_bd_pins $name/aclk$i]; incr i }
    connect_bd_net [get_bd_pins rst_x/interconnect_aresetn] [get_bd_pins $name/aresetn]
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

sc sc_ctrl 1 2 [list $CLK_K [pin clkgen/clk_50]]
connect_bd_intf_net [ipin sc_bar/M01_AXI] [ipin sc_ctrl/S00_AXI]
connect_bd_intf_net [ipin sc_ctrl/M00_AXI] [ipin vadd_push_0/s_axi_control]
connect_bd_intf_net [ipin sc_ctrl/M01_AXI] [ipin cms/s_axi_ctrl]

# push windows (spilling off: SPILL_LOG resets to 0 -> on-chip only, backpressure to the CPU when full)
set WINS {0 vadd_push_0/in1  1 vadd_push_0/in2}
foreach {p dst} $WINS {
    set w ppw_$p
    create_bd_cell -type module -reference pir_push_window_bd $w
    connect_bd_net $CLK_W [pin $w/aclk]
    connect_bd_net $RST_W [pin $w/aresetn]
    connect_bd_intf_net [ipin hub/m${p}_axi] [ipin $w/s_axi]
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

# host memory side: vadd_push.out -> S_AXI_B (the SmartConnect crosses kernel clock -> XDMA clock)
sc sc_host 1 1 [list $CLK_K]
connect_bd_intf_net [ipin vadd_push_0/m_axi_gmem2] [ipin sc_host/S00_AXI]
connect_bd_intf_net [ipin sc_host/M00_AXI] [ipin xdma_0/S_AXI_B]

# ------------------------------------------------------------------ address map
set M_AXI_B [get_bd_addr_spaces xdma_0/M_AXI_B]
assign_bd_address -target_address_space $M_AXI_B [get_bd_addr_segs hub/s_axi/*] -offset 0x0 -range 16M
assign_bd_address -target_address_space $M_AXI_B [get_bd_addr_segs vadd_push_0/s_axi_control/*] \
    -offset [expr {$KBASE + 0x30000}] -range 64K
assign_bd_address -target_address_space $M_AXI_B [get_bd_addr_segs cms/s_axi_ctrl/*] -offset [expr {$KBASE + 0x40000}] -range 256K
# hub -> windows: each window sees its own 2 MB (only addr[20:0] is decoded inside the window)
foreach {p dst} $WINS {
    assign_bd_address -target_address_space [get_bd_addr_spaces hub/m${p}_axi] [get_bd_addr_segs ppw_$p/s_axi/*] \
        -offset [expr {$p * 0x200000}] -range 2M
}
assign_bd_address -target_address_space [get_bd_addr_spaces vadd_push_0/Data_m_axi_gmem2] \
    [get_bd_addr_segs xdma_0/S_AXI_B/*] -offset $HOSTB -range 1T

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
    puts "BITSTREAM_OK: $top/build/bitstreams/$bitname.bit"
}
