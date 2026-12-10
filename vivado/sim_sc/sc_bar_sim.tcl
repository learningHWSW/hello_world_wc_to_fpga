# Adds tb_sc_bar.sv to the standalone sc_bar project (sim_sc/sc_bar_bd.tcl) and writes the xsim scripts.
set top [file normalize [file dirname [info script]]/..]
open_project $top/build/sim_sc_bar/sc_bar_sim.xpr
add_files -fileset sim_1 -norecurse $top/sim_sc/tb_sc_bar.sv
set_property top tb_sc_bar [get_filesets sim_1]
set_property top_lib xil_defaultlib [get_filesets sim_1]
launch_simulation -scripts_only
puts "SC_SIM_SCRIPTS_OK"
