# Loads the push-window bitstream into the U55C over the USB-JTAG cable (volatile: a cold reboot restores the
# flashed shell; nothing is written to flash).
#   vivado -mode batch -source program_jtag.tcl -tclargs <file.bit> [hw_server_url]
# DONE / configuration status: the property name differs between device families, so try the known ones.
proc cfg_done {d} {
    foreach p {REGISTER.CONFIG_STATUS.BIT14_DONE_PIN REGISTER.BOOT_STATUS REGISTER.CONFIG_STATUS} {
        if {![catch {get_property $p $d} v] && $v ne ""} { return "$p=$v" }
    }
    return "n/a"
}
# The U55C enumerates as xcu280_u55c (same JTAG IDCODE as the U280 die); match u55c in the part or the name.
proc find_u55c {} {
    foreach d [get_hw_devices] {
        if {[string match -nocase *u55c* [get_property PART $d]] || [string match -nocase *u55c* $d]} { return $d }
    }
    return ""
}
set bit [lindex $argv 0]
set url [expr {[llength $argv] > 1 ? [lindex $argv 1] : "localhost:3121"}]
if {![file exists $bit]} { puts "ERROR: no bitstream at $bit"; exit 1 }
open_hw_manager
connect_hw_server -url $url
if {[catch {set targets [get_hw_targets]}]} { set targets {} }   ;# errors when no cable is attached
if {[llength $targets] == 0} { puts "ERROR: no JTAG target (cable connected? hw_server running?)"; exit 1 }
open_hw_target [lindex $targets 0]
set dev [find_u55c]
if {$dev eq ""} { puts "ERROR: no U55C on the JTAG chain: [get_hw_devices]"; exit 1 }
current_hw_device $dev
set_property PROGRAM.FILE $bit $dev
program_hw_devices $dev
refresh_hw_device $dev
puts "PROGRAMMED: [get_property NAME $dev] with $bit ([cfg_done $dev])"
close_hw_target
disconnect_hw_server
