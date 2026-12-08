# Export one HLS kernel as a Vivado IP.
#   vitis_hls -f hls_ip.tcl                                   -> vadd_push (src_push/push_kernels.cpp)
#   HLS_TOP=vadd_persist HLS_SRC=src_push/vadd_persist.cpp vitis_hls -f hls_ip.tcl
#                                                             -> build/hls_<top>/sol/impl/ip
#   HLS_CSIM_TB=src_push/tb/<tb>.cpp ...                      -> C simulation only (build/csim_<top>), no export
# vadd_push: inputs in1 / in2 are AXI-Streams from the BAR push windows; out is an m_axi port to host memory.
# vadd_persist: same ports plus jobs_done; started once, jobs announced in-band (start-overhead test, version 2).
# -flow_target vitis keeps the interfaces the Vitis flow generates (s_axi_control with 64-bit buffer addresses,
# ap_ctrl_chain, m_axi defaults), 300 MHz target as on the Vitis U55C platform.
set here [file normalize [file dirname [info script]]]
set k    [expr {[info exists ::env(HLS_TOP)] ? $::env(HLS_TOP) : "vadd_push"}]
set src  [expr {[info exists ::env(HLS_SRC)] ? $::env(HLS_SRC) : "src_push/push_kernels.cpp"}]
set tb   [expr {[info exists ::env(HLS_CSIM_TB)] ? $::env(HLS_CSIM_TB) : ""}]
open_project -reset $here/build/[expr {$tb ne "" ? "csim_$k" : "hls_$k"}]
set_top $k
add_files [file normalize $here/$src]
if {$tb ne ""} { add_files -tb [file normalize $here/$tb] }
open_solution -reset sol -flow_target vitis
set_part xcu55c-fsvh2892-2L-e
create_clock -period 300MHz -name default
if {$tb ne ""} {
    csim_design
} else {
    csynth_design
    export_design -format ip_catalog -vendor wcbw.org -library hls -version 1.0 -ipname $k
}
close_project
exit
