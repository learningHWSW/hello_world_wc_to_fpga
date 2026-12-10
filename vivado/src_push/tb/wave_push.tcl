# xsim waveform setup for tb_push_rtl (make rtlsim-push-gui): vadd_push (v1, ap_ctrl_chain): the register writes,
# ap_start / ap_done / ap_continue, the dataflow processes and their FIFOs.
set t /tb_push_rtl
set d $t/dut
set groups [list \
    "clock / reset"              [list $t/clk $t/rst_n $t/cyc] \
    "s_axi_control (registers)"  [list $d/s_axi_control_AWVALID $d/s_axi_control_AWREADY $d/s_axi_control_AWADDR \
                                       $d/s_axi_control_WVALID $d/s_axi_control_WDATA \
                                       $d/s_axi_control_ARVALID $d/s_axi_control_ARADDR \
                                       $d/s_axi_control_RVALID $d/s_axi_control_RDATA] \
    "block control"              [list $d/ap_start $d/ap_idle $d/ap_ready $d/ap_done $d/ap_continue $d/out_r $d/size] \
    "in1 (data)"                 [list $d/in1_TVALID $d/in1_TREADY $d/in1_TDATA] \
    "in2 (data)"                 [list $d/in2_TVALID $d/in2_TREADY $d/in2_TDATA] \
    "entry_proc (out, size)"     [list $d/entry_proc_U0_ap_start $d/entry_proc_U0_ap_done \
                                       $d/Block_entry3_proc_U0_ap_start $d/Block_entry3_proc_U0_ap_done] \
    "arg FIFOs"                  [list $d/out_r_c_num_data_valid $d/vSize_loc_c_num_data_valid \
                                       $d/vSize_loc_c9_channel_num_data_valid $d/start_for_write_result_U0_empty_n] \
    "compute_add"                [list $d/compute_add_U0_ap_start $d/compute_add_U0_ap_idle $d/compute_add_U0_ap_done] \
    "outStream FIFO (64)"        [list $d/outStream_num_data_valid $d/outStream_empty_n $d/outStream_full_n] \
    "write_result"               [list $d/write_result_U0_ap_start $d/write_result_U0_ap_done] \
    "gmem2 write (out)"          [list $d/m_axi_gmem2_AWVALID $d/m_axi_gmem2_AWREADY $d/m_axi_gmem2_AWADDR $d/m_axi_gmem2_AWLEN \
                                       $d/m_axi_gmem2_WVALID $d/m_axi_gmem2_WREADY $d/m_axi_gmem2_WLAST \
                                       $d/m_axi_gmem2_BVALID $d/m_axi_gmem2_BREADY]]
foreach {name sigs} $groups {
    foreach s $sigs { if {![llength [get_objects $s]]} { puts "WAVE: no signal $s" } }
    add_wave_divider $name
    foreach s $sigs { add_wave $s }
}
log_wave -recursive $d   ;# record everything in the DUT, so any internal signal can be added later
puts "WAVE: signals added; type 'run all' (whole test, ~62 us) or e.g. 'run 2 us'"
