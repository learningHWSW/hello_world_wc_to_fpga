#!/usr/bin/env bash
# Give the card back to XRT without rebooting the server (run as root; --dry-run prints the steps).
#
#   sudo ./restore.sh [--dry-run] [--rescan-only]
#
#   1. unload the XDMA driver and remove the wcbw design from the PCI tree
#   2. over JTAG, tell the FPGA to reconfigure itself from its flash (Vivado boot_hw_device): the stock
#      xilinx_u55c_gen3x16_xdma_base_3 shell loads again. Then read the FPGA's status registers over JTAG
#      (DONE, end of startup, boot status) and report whether it really configured.
#   3. rescan PCI (a few tries, the link may take a moment to train); xclmgmt / xocl bind to the card; check
#      with xrt-smi
#
#   --rescan-only   skip 1 and 2: the FPGA is already reconfigured (e.g. an earlier run stopped after step 2)
#
# Seen on this card (2026-11-23): boot_hw_device reported "Booting from configuration memory device
# unsuccessful" after its 180 s wait, yet the FPGA had configured cleanly from flash (DONE=1, EOS=1, boot status
# INTERNAL_PROG=1, no errors) -- Vivado's own completion check timed out. So step 2 no longer stops on that
# error; the JTAG status read decides. If the card still does not come back after the rescan, a COLD power
# cycle of the server (not a plain reboot: that does not reset the FPGA) restores the flashed shell.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
DRY=0
RESCAN_ONLY=0
for a in "$@"; do
    case "$a" in
        --dry-run) DRY=1 ;;
        --rescan-only) RESCAN_ONLY=1 ;;
        *) echo "unknown argument $a"; exit 2 ;;
    esac
done
run() { echo "+ $*"; [ "$DRY" = 1 ] || "$@"; }
die() { echo "ERROR: $*" >&2; exit 1; }
[ "$DRY" = 1 ] || [ "$(id -u)" = 0 ] || die "run as root (sudo)"
SMI="$(command -v xrt-smi || command -v xbutil || true)"

if [ "$RESCAN_ONLY" = 0 ]; then
    command -v vivado >/dev/null || die "vivado not on PATH (source settings64.sh)"

    echo "== 1. release the wcbw design"
    run rm -f /run/wcbw_windows /run/wcbw_kernels /run/wcbw_v2_busy  # its push-window and kernel lists are no longer valid
    [ -d /sys/module/xdma ] && run rmmod xdma     # loaded? (no lsmod | grep -q: pipefail + SIGPIPE made that check fail)
    found=0
    for f in /sys/bus/pci/devices/*; do
        [ "$(cat "$f/vendor" 2>/dev/null)" = 0x10ee ] || continue
        found=1
        echo "   remove $(basename "$f") ($(cat "$f/device"))"
        run sh -c "echo 1 > $f/remove"
    done
    [ "$found" = 1 ] || echo "   no Xilinx device on PCI (nothing to remove)"

    echo "== 2. reconfigure the FPGA from flash over JTAG, then read its status"
    tcl="$(mktemp --suffix=.tcl)"
    cat > "$tcl" <<'EOF'
proc reg {d p} { if {[catch {get_property $p $d} v] || $v eq ""} { return "?" }; return $v }
open_hw_manager
connect_hw_server -url localhost:3121
if {[catch {set t [get_hw_targets]}] || [llength $t] == 0} { puts "ERROR: no JTAG target"; exit 1 }
open_hw_target [lindex $t 0]
set dev ""
foreach d [get_hw_devices] {
    if {[string match -nocase *u55c* [get_property PART $d]] || [string match -nocase *u55c* $d]} { set dev $d; break }
}
if {$dev eq ""} { puts "ERROR: no U55C on the chain (the U55C shows up as xcu280_u55c)"; exit 1 }
# boot_hw_device may report failure after its 180 s wait even when the flash image configured fine: keep going
if {[catch {boot_hw_device $dev} e]} { puts "NOTE: boot_hw_device reported: $e  -- checking the status registers" }
after 5000
refresh_hw_device -update_hw_probes false $dev
set ok 1
foreach slr {SLR0 SLR1 SLR2} {
    set b "REGISTER.BOOT_STATUS.$slr"
    set fields [list [reg $dev $b.BIT\[00\]_0_STATUS_VALID] [reg $dev $b.BIT\[02\]_0_INTERNAL_PROG] \
                     [reg $dev $b.BIT\[01\]_0_FALLBACK] [reg $dev $b.BIT\[03\]_0_WATCHDOG_TIMEOUT_ERROR] \
                     [reg $dev $b.BIT\[04\]_0_ID_ERROR] [reg $dev $b.BIT\[05\]_0_CRC_ERROR] \
                     [reg $dev $b.BIT\[06\]_0_WRAP_ERROR] [reg $dev $b.BIT\[07\]_0_SECURITY_ERROR]]
    puts "BOOT_STATUS $slr: valid/internal_prog/fallback/wdt/id/crc/wrap/security = $fields"
    if {[lrange $fields 0 1] ne {1 1} || [lsearch -exact [lrange $fields 3 end] 1] >= 0} { set ok 0 }
}
set c "REGISTER.CONFIG_STATUS.SLR0"
set done [reg $dev $c.BIT\[14\]_DONE_PIN]
set eos  [reg $dev $c.BIT\[04\]_END_OF_STARTUP_(EOS)_STATUS]
set crc  [reg $dev $c.BIT\[00\]_CRC_ERROR]
puts "CONFIG_STATUS SLR0: DONE=$done EOS=$eos CRC_ERROR=$crc"
if {$done ne "1" || $eos ne "1" || $crc ne "0"} { set ok 0 }
puts [expr {$ok ? "FPGA_CONFIGURED_FROM_FLASH" : "FPGA_NOT_CONFIGURED"}]
close_hw_target
disconnect_hw_server
EOF
    if [ "$DRY" = 1 ]; then
        echo "+ (cd /tmp/protoxl_vivado_root && vivado -mode batch -nojournal -nolog -source <boot_hw_device + status read>)"
    else
        out="$(mkdir -p /tmp/protoxl_vivado_root && cd /tmp/protoxl_vivado_root && vivado -mode batch -nojournal -nolog -source "$tcl" 2>&1)"   # scratch dir: no root-owned .Xil in the repo
        echo "$out" | grep -E "^(NOTE|ERROR|BOOT_STATUS|CONFIG_STATUS|FPGA_)" | sed 's/^/   /'
        if echo "$out" | grep -q "^FPGA_CONFIGURED_FROM_FLASH"; then
            echo "   FPGA configured cleanly from flash"
        else
            echo "   WARNING: the FPGA does not report a clean configuration; trying the rescan anyway."
            echo "            If the card does not appear below, cold power-cycle the server."
        fi
    fi
    rm -f "$tcl"
fi

echo "== 3. rescan PCI and check XRT"
seen=0
for try in 1 2 3; do
    run sh -c "echo 1 > /sys/bus/pci/rescan"
    [ "$DRY" = 1 ] && { seen=1; break; }
    sleep 3
    if lspci -d 10ee: | grep -qE "505c|505d"; then seen=1; break; fi
    echo "   try $try: no 10ee:505c/505d yet"
done
[ "$DRY" = 1 ] && { echo "(dry run)"; exit 0; }
lspci -d 10ee: | sed 's/^/   /'
[ "$seen" = 1 ] || die "the shell (10ee:505c/505d) is not on PCI after 3 rescans: cold power-cycle the server"
sleep 3
if [ -n "$SMI" ] && "$SMI" examine 2>&1 | grep -qi "xilinx_u55c"; then
    "$SMI" examine 2>&1 | grep -iE "BDF|xilinx_u55c" | sed 's/^/   /'
    echo "RESTORED: XRT sees the U55C shell again"
else
    die "the card is on PCI but XRT does not list it yet: check 'xrt-smi examine' in a minute, else cold power-cycle"
fi
