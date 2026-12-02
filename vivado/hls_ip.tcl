# Export vadd_push (src_push/push_kernels.cpp) as a Vivado IP.
#   vitis_hls -f hls_ip.tcl            -> build/hls_vadd_push/sol/impl/ip
# Inputs in1 / in2 are AXI-Streams from the BAR push windows; out is an m_axi port to host memory.
# -flow_target vitis keeps the interfaces the Vitis flow generates (s_axi_control with 64-bit buffer addresses,
# ap_ctrl_chain, m_axi defaults), 300 MHz target as on the Vitis U55C platform.
set here [file normalize [file dirname [info script]]]
set k    vadd_push
open_project -reset $here/build/hls_$k
set_top $k
add_files $here/src_push/push_kernels.cpp
open_solution -reset sol -flow_target vitis
set_part xcu55c-fsvh2892-2L-e
create_clock -period 300MHz -name default
csynth_design
export_design -format ip_catalog -vendor wcbw.org -library hls -version 1.0 -ipname $k
close_project
exit
