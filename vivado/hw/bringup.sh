#!/usr/bin/env bash
# Bring the vadd_push design (CPU WC pushes through BAR0 into vadd_push, ../bd/wcbw_bd.tcl) up on the U55C. Run as root
# (normally through the Makefile: make program):
#
#   sudo env PATH=$PATH ./bringup.sh [--bit <file.bit>] [--dry-run] [--no-program]
#        default bitstream: build/bitstreams/wcbw_vadd_push.bit
#
#   0. refuse if someone uses the card through XRT (FORCE=1 overrides)
#   1. detach the card from XRT (xocl / xclmgmt) and remove it from the PCI tree
#   2. load the bitstream over USB-JTAG (volatile: a cold power cycle restores the flashed XRT shell)
#   3. rescan PCI: the design appears as 10ee:9f30 (XDMA AXI-Bridge mode; no driver binds), or, for a PCIE=gen4x8x4
#      bitstream (slot bifurcated x8/x4/x4 in the BIOS), as two devices: link A 10ee:9f48 (Gen4 x8) + link B 9f44 (x4).
#      Steps 4-8 then run for each device (bus mastering is what link A needs; link B only carries pushes).
#   4. enable memory decoding AND bus mastering (vadd_push writes `out` to host memory through the slave bridge)
#   5. check BAR0 = 16 MB prefetchable (resource0_wc) and BAR2 = 1 MB. If they do not fit the slot's
#      window sized at boot for the XRT shell: then warm-reboot (sudo reboot) and run this script again
#      (a warm reboot keeps the FPGA image; --no-program skips reloading it)
#   6. one free 1 GB hugepage for the host buffers (XRT's host-memory reservation is released by step 1)
#   7. PAT: BAR0 must not be reserved yet by anyone with a non-WC type, or the WC mapping would be downgraded
#   8. record link / MPS / MRRS for the experiment log
#
# Undo: sudo ./restore.sh  (or a cold power cycle).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
top="$(cd "$here/.." && pwd)"
BIT="$top/build/bitstreams/wcbw_vadd_push.bit"
DRY=0
PROG=1
while [ $# -gt 0 ]; do
    case "$1" in
        --bit) BIT="$2"; shift 2 ;;
        --dry-run) DRY=1; shift ;;
        --no-program) PROG=0; shift ;;
        *) echo "unknown argument $1"; exit 2 ;;
    esac
done
run() { echo "+ $*"; [ "$DRY" = 1 ] || "$@"; }
die() { echo "ERROR: $*" >&2; exit 1; }
[ "$DRY" = 1 ] || [ "$(id -u)" = 0 ] || die "run as root (sudo env PATH=\$PATH $0)"
# design devices: 9f30 = Gen3 x16 (single link); 9f48 = Gen4 x8 link A, 9f44 = Gen4 x4 link B
find_dev() { for f in /sys/bus/pci/devices/*; do
    [ "$(cat "$f/vendor" 2>/dev/null)" = 0x10ee ] || continue
    case "$(cat "$f/device" 2>/dev/null)" in 0x9f30|0x9f48|0x9f44) basename "$f" ;; esac; done; true; }
devid() { cat /sys/bus/pci/devices/$1/device; }

if [ "$PROG" = 1 ]; then
    [ -f "$BIT" ] || die "bitstream not found: $BIT (make bitstream)"
    command -v vivado >/dev/null || die "vivado not on PATH (sudo env PATH=\$PATH ...)"
    echo "== 0. is anyone using the card?"
    busy=""
    for f in /sys/bus/pci/devices/*; do
        [ "$(cat "$f/vendor" 2>/dev/null)" = 0x10ee ] || continue
        for d in "$f"/drm/renderD* "$f"/drm/card*; do
            [ -e "$d" ] || continue
            p="$(fuser "/dev/dri/$(basename "$d")" 2>/dev/null | xargs || true)"
            [ -n "$p" ] && busy="$busy /dev/dri/$(basename "$d"): pids $p;"
        done
    done
    if [ -n "$busy" ]; then
        echo "   IN USE:$busy"
        [ "${FORCE:-0}" = 1 ] || die "the card is in use (FORCE=1 to proceed anyway)"
    fi
    echo "== 1. detach from XRT"
    for f in /sys/bus/pci/devices/*; do
        [ "$(cat "$f/vendor" 2>/dev/null)" = 0x10ee ] || continue
        b="$(basename "$f")"; drv=""
        [ -L "$f/driver" ] && drv="$(basename "$(readlink "$f/driver")")"
        echo "   $b device $(cat "$f/device") driver ${drv:-none}"
        [ -n "$drv" ] && run sh -c "echo $b > /sys/bus/pci/drivers/$drv/unbind"
        run sh -c "echo 1 > $f/remove"
    done
    echo "== 2. program over JTAG"
    command -v hw_server >/dev/null && { pgrep -x hw_server >/dev/null || run sh -c "hw_server -d >/dev/null 2>&1"; }
    BITA="$(readlink -f "$BIT")"
    run sh -c "mkdir -p /tmp/wcbw_vivado_root && cd /tmp/wcbw_vivado_root && vivado -mode batch -nojournal -nolog -source '$here/program_jtag.tcl' -tclargs '$BITA'"
    echo "== 3. rescan PCI"
    run sh -c "echo 1 > /sys/bus/pci/rescan"
    [ "$DRY" = 1 ] || sleep 2
fi
DEVS="$(find_dev)"
[ "$DRY" = 1 ] && DEVS="${DEVS:-<bdf>}"
[ -n "$DEVS" ] || die "no design device (10ee:9f30, or 9f48 + 9f44) after rescan (warm reboot, then: $0 --no-program)"
if [ "$DRY" = 0 ]; then
    ids="$(for d in $DEVS; do devid $d; done | sort | xargs)"
    case "$ids" in
        0x9f30) echo "   layout gen3x16: $DEVS" ;;
        "0x9f44 0x9f48") echo "   layout gen4x8x4: $(for d in $DEVS; do echo -n "$d=$(devid $d) "; done)" ;;
        0x9f48) die "only link A (9f48) is on PCI, link B (9f44, Gen4 x4 on edge lanes 8-11) is missing: is the slot
       bifurcated x8/x4/x4 in the BIOS? If it is: the host's x4 port had no window at boot -> warm-reboot
       (sudo reboot; the FPGA keeps this image), then: sudo env PATH=\$PATH $0 --no-program" ;;
        *) die "unexpected set of design devices: $ids" ;;
    esac
fi

for BDF in $DEVS; do
S=/sys/bus/pci/devices/$BDF
ID="$( [ "$DRY" = 1 ] && echo '<id>' || devid $BDF )"
case "$ID" in 0x9f48) WANT="16.0 GT/s x8" ;; 0x9f44) WANT="16.0 GT/s x4" ;; *) WANT="8.0 GT/s x16" ;; esac
echo; echo "######## device $BDF ($ID), built for $WANT"

echo "== 4. memory decoding + bus master"
run sh -c "echo 1 > $S/enable"
if [ "$DRY" = 0 ]; then
    cmd=$(setpci -s "$BDF" COMMAND)
    run setpci -s "$BDF" COMMAND=$(printf "%04x" $(( 0x$cmd | 0x6 )))
    cmd=$(setpci -s "$BDF" COMMAND)
    [ $(( 0x$cmd & 0x6 )) = 6 ] && echo "   PCI command 0x$cmd: memory + bus master enabled" || die "PCI command 0x$cmd"
fi

echo "== 5. BARs"
if [ "$DRY" = 0 ]; then
    awk '{s=strtonum($1); e=strtonum($2); if (e>0) printf "   BAR%d 0x%x %d MB flags %s\n", NR-1, s, (e-s+1)/1048576, $3}' $S/resource | head -6
    b0=$(awk 'NR==1 {s=strtonum($1); e=strtonum($2); if (e>0) print e-s+1; else print 0}' $S/resource)
    [ "$b0" = 16777216 ] && [ -e $S/resource0_wc ] || {
        echo "   BAR0 (16 MB) not placed or no resource0_wc: the slot window was sized at boot for the XRT shell."
        echo "   Warm-reboot now (sudo reboot; the FPGA keeps this image), then: sudo env PATH=\$PATH $0 --no-program"
        exit 1; }
    echo "   BAR0 16 MB prefetchable, resource0_wc present"
    if [ "$ID" != 0x9f44 ]; then
        b2=$(awk 'NR==3 {s=strtonum($1); e=strtonum($2); if (e>0) print e-s+1; else print 0}' $S/resource)
        [ "$b2" = 1048576 ] || { echo "   BAR2 (1 MB, control) not placed: warm-reboot, then $0 --no-program"; exit 1; }
    fi
fi

echo "== 6. PAT entries over BAR0 (before the test maps it: should be none, or write-combining)"
if [ "$DRY" = 0 ]; then
    start=$(awk 'NR==1 {printf "%016x", strtonum($1)}' $S/resource)
    ent="$(grep -i "0x$start-" /sys/kernel/debug/x86/pat_memtype_list || true)"
    echo "   ${ent:-<no entry: nobody has mapped BAR0 yet -- the resource0_wc mapping of the host program will reserve it WC>}"
    if [ -n "$ent" ] && ! echo "$ent" | grep -q write-combining; then
        echo "   WARNING: BAR0 already reserved non-WC; a WC mapping would be downgraded. Remove whatever mapped it."
    fi
fi

echo "== 7. link"
if [ "$DRY" = 0 ]; then
    got="$(cat $S/current_link_speed | awk '{print $1}') GT/s x$(cat $S/current_link_width)"
    echo "   $got (built for $WANT)"
    [ "$got" = "$WANT" ] || echo "   WARNING: trained below what the bitstream is built for (BIOS bifurcation / slot speed?)"
    lspci -s "$BDF" -vv 2>/dev/null | grep -E "MaxPayload|MaxReadReq|LnkSta:" | sed 's/^\s*/   /'
fi
done

echo
echo "== 8. 1 GB hugepage"
H=/sys/kernel/mm/hugepages/hugepages-1048576kB
if [ "$DRY" = 0 ]; then
    if [ "$(cat $H/free_hugepages)" -lt 1 ]; then
        run sh -c "echo $(( $(cat $H/nr_hugepages) + 1 )) > $H/nr_hugepages"
    fi
    echo "   1 GB hugepages: total $(cat $H/nr_hugepages) free $(cat $H/free_hugepages)"
    [ "$(cat $H/free_hugepages)" -ge 1 ] || die "no free 1 GB hugepage (memory fragmented: reboot, keep hugepages=4 on the cmdline)"
fi
echo
echo "== 9. push windows and kernels of this bitstream -> /run/wcbw_windows, /run/wcbw_kernels (the host programs touch no others)"
W="${BIT%.bit}.windows"
if [ -f "$W" ]; then
    run sh -c "cp '$W' /run/wcbw_windows"
    echo "   windows: $(cat "$W")"
else
    run rm -f /run/wcbw_windows
    echo "   WARNING: $W not found (bitstream built before the list existed): host programs will refuse to run"
fi
K="${BIT%.bit}.kernels"   # kernels of this bitstream -> /run/wcbw_kernels (v2 touches vadd_none only if listed)
if [ -f "$K" ]; then
    run sh -c "cp '$K' /run/wcbw_kernels"
    echo "   kernels: $(cat "$K")"
else
    run rm -f /run/wcbw_kernels
    echo "   (no $K: bitstream built before the kernel list; start_overhead_v2 will refuse to run)"
fi
run rm -f /run/wcbw_v2_busy   # the kernels were just reset: no vadd_none job is half done
echo "READY: sudo $top/host/wcbw_host -o <results dir>        (or: make run [PCIE=gen4x8x4])"
echo "       give the card back afterwards: sudo env PATH=\$PATH $here/restore.sh"
