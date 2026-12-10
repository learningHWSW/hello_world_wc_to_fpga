# xsim waveform setup for tb_none_rtl (make rtlsim-none-gui): the free-running vadd_none's handshakes and FIFOs.
set t /tb_none_rtl
set d $t/dut
set groups [list \
    "clock / reset"          [list $t/clk $t/rst_n $t/cyc] \
    "in1 (header, data)"     [list $d/in1_TVALID $d/in1_TREADY $d/in1_TDATA] \
    "in2 (data)"             [list $d/in2_TVALID $d/in2_TREADY $d/in2_TDATA] \
    "compute_add"            [list $d/compute_add_U0_ap_start $d/compute_add_U0_ap_idle $d/compute_add_U0_ap_done] \
    "args FIFO (2)"          [list $d/args_empty_n $d/args_full_n] \
    "outStream FIFO (64)"    [list $d/outStream_num_data_valid $d/outStream_empty_n $d/outStream_full_n] \
    "write_result"           [list $d/write_result_U0_ap_start $d/write_result_U0_ap_done] \
    "gmem2 write (out)"      [list $d/m_axi_gmem2_AWVALID $d/m_axi_gmem2_AWREADY $d/m_axi_gmem2_AWADDR $d/m_axi_gmem2_AWLEN \
                                   $d/m_axi_gmem2_WVALID $d/m_axi_gmem2_WREADY $d/m_axi_gmem2_WLAST \
                                   $d/m_axi_gmem2_BVALID $d/m_axi_gmem2_BREADY]]
foreach {name sigs} $groups {
    foreach s $sigs { if {![llength [get_objects $s]]} { puts "WAVE: no signal $s" } }
    add_wave_divider $name
    foreach s $sigs { add_wave $s }
}
log_wave -recursive $d   ;# record everything in the DUT, so any internal signal can be added later
puts "WAVE: signals added; type 'run all' (whole test, ~37 us) or e.g. 'run 2 us'"
