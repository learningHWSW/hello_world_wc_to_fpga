# xsim waveform setup for tb_sys_rtl (make rtlsim-sys-gui): the whole input path, hub -> windows -> kernels.
# Each call: windows soft-reset, then (v1) registers + ap_start or (v2) the header line, then in1 / in2 in 64-line
# pieces alternating windows. 'ver' / 'call_lines' in the first group say which call is on.
set t /tb_sys_rtl
set groups [list \
    "call (ver 1 = v1, 2 = v2)"   [list $t/clk $t/rst_n $t/cyc $t/ver $t/call_lines] \
    "host writes -> hub"          [list $t/h_awvalid $t/h_awready $t/h_awaddr $t/h_wvalid $t/h_wready] \
    "v1: window 0 (in1)"          [list $t/w0/s_axi_wvalid $t/w0/s_axi_wready $t/w0/u/lines_in $t/w0/u/lines_out \
                                        $t/w0/m_axis_tvalid $t/w0/m_axis_tready] \
    "v1: window 1 (in2)"          [list $t/w1/s_axi_wvalid $t/w1/s_axi_wready $t/w1/u/lines_in $t/w1/u/lines_out \
                                        $t/w1/m_axis_tvalid $t/w1/m_axis_tready] \
    "v1: vadd_push"               [list $t/c_awvalid $t/c_awaddr $t/c_arvalid $t/v1/ap_start $t/v1/ap_idle \
                                        $t/v1/ap_done $t/v1/ap_continue $t/v1/outStream_num_data_valid \
                                        $t/k1_awvalid $t/k1_wvalid] \
    "v2: window 2 (header, in1)"  [list $t/w2/s_axi_wvalid $t/w2/s_axi_wready $t/w2/u/lines_in $t/w2/u/lines_out \
                                        $t/w2/m_axis_tvalid $t/w2/m_axis_tready] \
    "v2: window 3 (in2)"          [list $t/w3/s_axi_wvalid $t/w3/s_axi_wready $t/w3/u/lines_in $t/w3/u/lines_out \
                                        $t/w3/m_axis_tvalid $t/w3/m_axis_tready] \
    "v2: vadd_none"               [list $t/v2/compute_add_U0_ap_start $t/v2/compute_add_U0_ap_idle \
                                        $t/v2/args_empty_n $t/v2/outStream_num_data_valid \
                                        $t/v2/write_result_U0_ap_start $t/k2_awvalid $t/k2_awaddr $t/k2_wvalid]]
foreach {name sigs} $groups {
    foreach s $sigs { if {![llength [get_objects $s]]} { puts "WAVE: no signal $s" } }
    add_wave_divider $name
    foreach s $sigs { add_wave $s }
}
log_wave -recursive $t   ;# record everything, so any internal signal can be added later
puts "WAVE: signals added; type 'run all' (whole test: ~37 us up to 1024 lines, the GUI default) or e.g. 'run 5 us'"
