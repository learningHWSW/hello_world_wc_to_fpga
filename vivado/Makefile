# Vivado flow for hello_world_wc_to_fpga: CPU write-combining pushes through BAR0 into vadd_push.
#   XDMA bridge (Gen3 x16, or PCIE=gen4x8x4: two Gen4 bridges x8 + x4) -> hub(s) -> push windows 0/1 -> vadd_push
#   -> out to host memory (slave bridge), + CMS
# `make` alone prints the help below.
JOBS    ?= 4
WIN_MHZ ?= 200
KERNEL_MHZ ?=
# fixed: the host programs always write their CSVs to results/
OUT      = results
# PCIE=gen3x16 (default): one Gen3 x16 link.  PCIE=gen4x8x4: slot bifurcated x8/x4/x4 in the BIOS, two Gen4 links
# (x8: in1 windows + control + results, x4: in2 windows); bitstreams / build dirs get the suffix _gen4x8x4.
PCIE    ?= gen3x16
ifeq ($(filter $(PCIE),gen3x16 gen4x8x4),)
$(error PCIE must be gen3x16 or gen4x8x4, not '$(PCIE)')
endif
PSFX    = $(if $(filter gen4x8x4,$(PCIE)),_gen4x8x4,)
export WCBW_PCIE := $(PCIE)
# KERNEL_MHZ=300: vadd_push on a 300 MHz clock (Vitis U55C kernel clock); empty = window clock (200 MHz)
export WCBW_KERNEL_MHZ := $(KERNEL_MHZ)
export WCBW_DESIGN     := vadd_push

BIT      = wcbw_vadd_push$(PSFX)
BITFILE  = build/bitstreams/$(BIT).bit
VDIR     = build/vivado_vadd_push$(PSFX)
IP_STAMP = build/hls_vadd_push/sol/impl/ip/component.xml
CSV      = $(OUT)/pcie_bw_vivado_vadd_push$(PSFX).csv
# kernel-start overhead test: vadd_push (version 1, ap_start per call) + vadd_none (version 2: the same kernel with
# ap_ctrl_none, free-running, its arguments in a header line)
OH_BIT        = wcbw_overhead$(PSFX)
OH_BITFILE    = build/bitstreams/$(OH_BIT).bit
OH_VDIR       = build/vivado_overhead$(PSFX)
NONE_STAMP    = build/hls_vadd_none/sol/impl/ip/component.xml
PULL_STAMP    = build/hls_vadd_pull/sol/impl/ip/component.xml
OH_STAMPS     = $(IP_STAMP) $(NONE_STAMP) $(PULL_STAMP)
DRV           = build/hls_$(1)/sol/impl/misc/drivers/$(1)_v1_0/src
OH_HOSTS      = host/start_overhead_v1 host/start_overhead_v2 host/start_overhead_v3
# CSV names follow the layout the host programs DETECT (link B 10ee:9f44 present -> _gen4x8x4), so compare reads
# what run-v* just wrote even without PCIE=...; an explicit PCIE= on the command line wins
RUN_PSFX      = $(if $(filter command line environment,$(origin PCIE)),$(PSFX),$(if $(shell grep -lx 0x9f44 /sys/bus/pci/devices/*/device 2>/dev/null),_gen4x8x4,))
OH_CSVS       = $(foreach v,1 2 3,$(OUT)/start_overhead_cold_v$(v)$(RUN_PSFX).csv)

define HELP_TEXT
Vivado flow: CPU write-combining pushes through BAR0 -> hub -> push windows 0/1 -> vadd_push.

Build (no root):
  make all              bitstream + host
  make ip               HLS: export vadd_push (src_push/push_kernels.cpp) as Vivado IP        (~2 min)
  make bd               build + validate the block design only -> build/addr_map_$(BIT).txt    (~5 min)
  make bitstream        synthesis + implementation -> $(BITFILE)      (hours)
  make host             host program -> host/wcbw_host
  make wc-size          measure the CPU's write-combining buffers (no card, no root)
  make host-wc-latency  WC write -> FPGA latency program -> host/wc_latency
  make host-win-probe   per-window PAT type + WC push speed program -> host/win_probe
  make status           bitstream present? timing (WNS / WHS) of the last build
  make csim             HLS C-simulation of vadd_push, vadd_none and vadd_pull                     (~1 min)
  make rtlsim-none      xsim RTL simulation of the exported vadd_none (HLS cosim does not support ap_ctrl_none
                        with m_axi): src_push/tb/tb_none_rtl.sv                                (~1 min)
  make rtlsim-push      the same for vadd_push (args + ap_start per call): src_push/tb/tb_push_rtl.sv
  make rtlsim-pull      the same for vadd_pull (v3: inputs read from memory, 1.5 us read delay): src_push/tb/tb_pull_rtl.sv
  make rtlsim-none-gui  the vadd_none test in the xsim GUI (waveforms, needs X): handshakes, FIFOs, writes
                        preloaded from src_push/tb/wave_none.tcl; then 'run all' in its Tcl console
  make rtlsim-push-gui  the vadd_push test in the xsim GUI: register writes, ap_start .. ap_done .. ap_continue,
                        dataflow processes and FIFOs (src_push/tb/wave_push.tcl)
  make rtlsim-sys       the whole input path: hub + push windows 0-3 + vadd_push (v1) + vadd_none (v2), driven
                        like start_overhead_v1 / v2 (src_push/tb/tb_sys_rtl.sv): cycles and push GB/s per size,
                        and where anything stalls. CPU / PCIe / XDMA are not in it: the writer offers a line per
                        cycle. SYS_ARGS="-testplusarg gap=N | shuffle=N | maxlines=N" (see the testbench)
  make rtlsim-sys-gui   the same in the xsim GUI (src_push/tb/wave_sys.tcl); default SYS_ARGS up to 1024 lines
  make rtlsim-scbar     sc_bar alone (XDMA -> SmartConnect -> hub), as the overhead design sets it up: GB/s of
                        back-to-back 64 B writes with 32 / 8 writes in flight (sim_sc/)                 (~5 min)
  make clean            remove the host binary, tool logs and .Xil scratch (keeps build/ and the bitstream)
  make cleanall         clean + remove build/ entirely, INCLUDING the bitstream (hours to rebuild);
                        results/ is kept

Run on the card (asks for sudo; takes the card away from XRT until `make restore`):
  make program          load $(BITFILE) over JTAG + prepare the device   (hw/bringup.sh)
                        BAR0 not placed -> sudo reboot, then: make program BRINGUP_ARGS=--no-program
  make run              measure vadd_push -> $(CSV)
  make win-probe        sudo: PAT memory type and cold / warm WC push speed of every push window (discard mode),
                        then windows 0/1 (v1) and 2/3 (v2) in normal mode: push speed, kernel idle vs running
  make wc-latency       sudo: WC write -> FPGA latency (push window in discard mode) -> $(OUT)/wc_latency$(RUN_PSFX).csv
  make restore          give the card back to XRT   (hw/restore.sh)

Variables (current):  PCIE=$(PCIE)  JOBS=$(JOBS)  WIN_MHZ=$(WIN_MHZ)  KERNEL_MHZ=$(or $(KERNEL_MHZ),<window clock>)
                      BRINGUP_ARGS=$(BRINGUP_ARGS)
  The host programs take no options: sizes, iterations, CPU and output directory are fixed in the source.

Typical session:
  make all && make program && make run && make restore

Two Gen4 links (slot bifurcated x8/x4/x4 in the BIOS): add PCIE=gen4x8x4 to every make command, e.g.
  make all PCIE=gen4x8x4 && make program PCIE=gen4x8x4 && make run PCIE=gen4x8x4 && make restore
  link A Gen4 x8 (10ee:9f48): in1, kernel control, results;  link B Gen4 x4 (10ee:9f44): in2.
  The host programs detect the layout from the devices present; CSVs get the suffix _gen4x8x4.

Kernel-start overhead test (bitstream $(OH_BIT).bit = vadd_push on windows 0/1 + vadd_none on windows 2/3 + vadd_pull):
  version 1  host/start_overhead_v1: the host writes out / size and sets ap_start of vadd_push for every call
  version 2  host/start_overhead_v2: vadd_none = vadd_push with ap_ctrl_none (free-running, no control registers);
             out / size come in a header line before the data
  version 3  host/start_overhead_v3: vadd_pull = vadd_push reading in1 / in2 from host memory itself (XDMA slave
             bridge, PCIe reads); the host writes in1 / in2 / out / size + ap_start, no push
  make all-overhead       bitstream-overhead + host-overhead
  make ip-overhead        HLS IPs of vadd_push, vadd_none and vadd_pull (src_push/vadd_none.cpp, vadd_pull.cpp)
  make bd-overhead        build + validate the overhead block design only                       (~5 min)
  make bitstream-overhead -> $(OH_BITFILE)    (hours)
  make host-overhead      -> $(OH_HOSTS)
  make status-overhead    bitstream present? timing of the last overhead build
  make program-overhead   sudo: load $(OH_BITFILE) (hw/bringup.sh, same checks as make program)
  make run-v1             sudo: version 1, cold calls -> $(OUT)/start_overhead_cold_v1$(RUN_PSFX).csv
  make run-v2             sudo: version 2, cold calls -> $(OUT)/start_overhead_cold_v2$(RUN_PSFX).csv
  make run-v3             sudo: version 3, cold calls -> $(OUT)/start_overhead_cold_v3$(RUN_PSFX).csv
  make compare            v1 vs v2: push GB/s, start / call cost; v1 vs v3: push vs pull GB/s
                          (host/compare_overhead.py)
  make run-overhead       run-v1 + run-v2 + run-v3 + compare
  make push-probe         sudo: where v2's push rate goes: the same input pushed with / without the kernels, both
                          window pairs, both layouts, header / in2 first, v2 realigned; which shifts of in1 are
                          slow; 1 / 2 / 4 cores pushing at once (host/push_probe.cpp)                    (~2 s)
  Session: make all-overhead && make program-overhead && make run-overhead && make restore
endef
export HELP_TEXT

.DEFAULT_GOAL := help
.PHONY: help all ip bd bitstream host wc-size host-wc-latency wc-latency host-win-probe win-probe push-probe clean-host clean cleanall status program run restore csim \
        rtlsim-none rtlsim-none-gui rtlsim-push rtlsim-push-gui rtlsim-sys rtlsim-sys-gui rtlsim-scbar all-overhead ip-overhead bd-overhead bitstream-overhead host-overhead status-overhead program-overhead \
        run-v1 run-v2 run-v3 compare run-overhead rtlsim-pull

help:
	@printf '%s\n' "$$HELP_TEXT"

all: bitstream host

# ------------------------------------------------------------------ build
ip: $(IP_STAMP)
$(IP_STAMP): hls_ip.tcl src_push/push_kernels.cpp
	mkdir -p build && vitis_hls -f hls_ip.tcl > build/hls_vadd_push.log

bd: $(IP_STAMP)
	WCBW_VIVADO_DIR=$(CURDIR)/build/vivado_bd_vadd_push$(PSFX) vivado -mode batch -nojournal -log build/bd_vadd_push$(PSFX).log \
	  -source bd/wcbw_bd.tcl -tclargs validate $(JOBS) $(WIN_MHZ)

bitstream: $(IP_STAMP)
	WCBW_VIVADO_DIR=$(CURDIR)/$(VDIR) vivado -mode batch -nojournal -log build/bitstream_$(BIT).log \
	  -source bd/wcbw_bd.tcl -tclargs bitstream $(JOBS) $(WIN_MHZ)
	@grep -E "^(TIMING:|BITSTREAM_OK)" build/bitstream_$(BIT).log || true

host: host/wcbw_host
host/wcbw_host: host/wcbw_host.cpp host/pcie_links.h $(IP_STAMP)
	g++ -std=c++17 -O2 -Wall -o $@ $< -pthread -Ibuild/hls_vadd_push/sol/impl/misc/drivers/vadd_push_v1_0/src

wc-size: host/wc_size
	host/wc_size
host/wc_size: host/wc_size.cpp
	g++ -std=c++17 -O2 -Wall -Wextra -o $@ $<

host-win-probe: host/win_probe
host/win_probe: host/win_probe.cpp host/overhead_common.h host/pcie_links.h
	g++ -std=c++17 -O2 -Wall -Wextra -o $@ $<
host/push_probe: host/push_probe.cpp host/overhead_common.h host/pcie_links.h
	g++ -std=c++17 -O2 -Wall -Wextra -o $@ $< -pthread

host-wc-latency: host/wc_latency
host/wc_latency: host/wc_latency.cpp host/overhead_common.h host/pcie_links.h
	g++ -std=c++17 -O2 -Wall -Wextra -o $@ $<

# ------------------------------------------------------------------ kernel-start overhead test (build)
csim:
	mkdir -p build
	HLS_CSIM_TB=src_push/tb/tb_push.cpp vitis_hls -f hls_ip.tcl > build/csim_vadd_push.log 2>&1 || true
	@grep -E "CSIM (PASS|FAIL)" build/csim_vadd_push.log || { echo "vadd_push C-sim failed: build/csim_vadd_push.log"; exit 1; }
	HLS_TOP=vadd_none HLS_SRC=src_push/vadd_none.cpp HLS_CSIM_TB=src_push/tb/tb_none.cpp \
	  vitis_hls -f hls_ip.tcl > build/csim_vadd_none.log 2>&1 || true
	@grep -E "CSIM (PASS|FAIL)" build/csim_vadd_none.log || { echo "vadd_none C-sim failed: build/csim_vadd_none.log"; exit 1; }
	HLS_TOP=vadd_pull HLS_SRC=src_push/vadd_pull.cpp HLS_CSIM_TB=src_push/tb/tb_pull.cpp \
	  vitis_hls -f hls_ip.tcl > build/csim_vadd_pull.log 2>&1 || true
	@grep -E "CSIM (PASS|FAIL)" build/csim_vadd_pull.log || { echo "vadd_pull C-sim failed: build/csim_vadd_pull.log"; exit 1; }
	@! grep -q "CSIM FAIL" build/csim_vadd_push.log build/csim_vadd_none.log build/csim_vadd_pull.log

# RTL simulation in xsim of the exported kernel RTL (Vitis HLS cosim refuses vadd_none: ap_ctrl_none + m_axi,
# [COSIM 212-345]); vadd_push gets the same kind of testbench for a direct comparison. xelab single-threaded (shared server).
#   make rtlsim-none / rtlsim-push   -> build/rtlsim_<kernel>/xsim.log
# the same test in the xsim GUI (make rtlsim-<kernel>-gui): elaborated with debug info in build/rtlsim_vadd_<kernel>_gui,
# signals preloaded from src_push/tb/wave_<kernel>.tcl
define RTLSIM_GUI_RULE
rtlsim-$(1)-gui: build/hls_vadd_$(1)/sol/impl/ip/component.xml src_push/tb/tb_$(1)_rtl.sv src_push/tb/rtl_tb_common.svh src_push/tb/rtl_tb_axil.svh src_push/tb/wave_$(1).tcl
	rm -rf build/rtlsim_vadd_$(1)_gui && mkdir -p build/rtlsim_vadd_$(1)_gui
	cd build/rtlsim_vadd_$(1)_gui && V=../hls_vadd_$(1)/sol/impl/verilog && \
	  xvlog -i $$$$V $$$$V/*.v > xvlog.log 2>&1 && \
	  xvlog -sv -i ../../src_push/tb ../../src_push/tb/tb_$(1)_rtl.sv >> xvlog.log 2>&1 && \
	  xelab --mt off -debug typical -timescale 1ns/1ps tb_$(1)_rtl -s tb > xelab.log 2>&1 || \
	  { echo "vadd_$(1) GUI sim failed to build: build/rtlsim_vadd_$(1)_gui/*.log"; exit 1; }
	cd build/rtlsim_vadd_$(1)_gui && xsim tb -gui -tclbatch ../../src_push/tb/wave_$(1).tcl
endef
define RTLSIM_RULE
rtlsim-$(1): build/hls_vadd_$(1)/sol/impl/ip/component.xml src_push/tb/tb_$(1)_rtl.sv src_push/tb/rtl_tb_common.svh src_push/tb/rtl_tb_axil.svh
	rm -rf build/rtlsim_vadd_$(1) && mkdir -p build/rtlsim_vadd_$(1)
	cd build/rtlsim_vadd_$(1) && V=../hls_vadd_$(1)/sol/impl/verilog && \
	  xvlog -i $$$$V $$$$V/*.v > xvlog.log 2>&1 && \
	  xvlog -sv -i ../../src_push/tb ../../src_push/tb/tb_$(1)_rtl.sv >> xvlog.log 2>&1 && \
	  xelab --mt off -debug off -timescale 1ns/1ps tb_$(1)_rtl -s tb > xelab.log 2>&1 && xsim tb -R > xsim.log 2>&1 || \
	  { echo "vadd_$(1) RTL sim failed to build / run: build/rtlsim_vadd_$(1)/*.log"; exit 1; }
	@grep -E "call|job|phase|RTLSIM|wrong|timeout|drained" build/rtlsim_vadd_$(1)/xsim.log
	@grep -q "^RTLSIM PASS" build/rtlsim_vadd_$(1)/xsim.log
endef
$(eval $(call RTLSIM_RULE,none))
# the same test in the xsim GUI: elaborated with debug info (build/rtlsim_vadd_none_gui), signals from wave_none.tcl
$(eval $(call RTLSIM_RULE,push))
$(eval $(call RTLSIM_RULE,pull))
$(eval $(call RTLSIM_GUI_RULE,none))
$(eval $(call RTLSIM_GUI_RULE,push))

# whole input path (hub + windows + both kernels), one build with debug info for both targets
SYS_DIR  = build/rtlsim_sys
SYS_ARGS ?=
$(SYS_DIR)/.built: $(IP_STAMP) $(NONE_STAMP) rtl/pir_push_window.v rtl/pir_push_window_bd.v rtl/pir_bypass_hub.v \
                   src_push/tb/tb_sys_rtl.sv src_push/tb/rtl_tb_axil.svh
	rm -rf $(SYS_DIR) && mkdir -p $(SYS_DIR)
	cd $(SYS_DIR) && V1=../hls_vadd_push/sol/impl/verilog && V2=../hls_vadd_none/sol/impl/verilog && \
	  xvlog ../../rtl/pir_push_window.v ../../rtl/pir_push_window_bd.v ../../rtl/pir_bypass_hub.v > xvlog.log 2>&1 && \
	  xvlog -i $$V1 $$V1/*.v $$V2/*.v >> xvlog.log 2>&1 && \
	  xvlog -sv -i ../../src_push/tb ../../src_push/tb/tb_sys_rtl.sv >> xvlog.log 2>&1 && \
	  xelab --mt off -debug typical -timescale 1ns/1ps tb_sys_rtl -s tb > xelab.log 2>&1 || \
	  { echo "system sim failed to build: $(SYS_DIR)/*.log"; exit 1; }
	touch $@
rtlsim-sys: $(SYS_DIR)/.built
	cd $(SYS_DIR) && xsim tb -R $(SYS_ARGS) > xsim.log 2>&1 || { echo "system sim failed: $(SYS_DIR)/xsim.log"; exit 1; }
	@sed -n '/^system sim/,/^RTLSIM/p' $(SYS_DIR)/xsim.log
	@grep -q "^RTLSIM PASS" $(SYS_DIR)/xsim.log
# sc_bar alone (the SmartConnect between the XDMA and the hub), as the overhead design configures it
SCB_SIM = build/sim_sc_bar/sc_bar_sim.sim/sim_1/behav/xsim
rtlsim-scbar: sim_sc/sc_bar_bd.tcl sim_sc/sc_bar_sim.tcl sim_sc/tb_sc_bar.sv
	vivado -mode batch -nojournal -log build/sim_sc_bar_bd.log -source sim_sc/sc_bar_bd.tcl > /dev/null || \
	  { echo "failed: build/sim_sc_bar_bd.log"; exit 1; }
	vivado -mode batch -nojournal -log build/sim_sc_bar_sim.log -source sim_sc/sc_bar_sim.tcl > /dev/null || \
	  { echo "failed: build/sim_sc_bar_sim.log"; exit 1; }
	cd $(SCB_SIM) && bash compile.sh > compile.out 2>&1 && bash elaborate.sh > elaborate.out 2>&1 || \
	  { echo "failed: $(SCB_SIM)/*.out"; exit 1; }
	@cd $(SCB_SIM) && for a in maxout=32 maxout=8; do xsim tb_sc_bar_behav -R -testplusarg $$a | grep '^SCBAR'; done
rtlsim-sys-gui: $(SYS_DIR)/.built
	cd $(SYS_DIR) && xsim tb -gui $(or $(SYS_ARGS),-testplusarg maxlines=1024) -tclbatch ../../src_push/tb/wave_sys.tcl

all-overhead: bitstream-overhead host-overhead

ip-overhead: $(OH_STAMPS)
$(NONE_STAMP): hls_ip.tcl src_push/vadd_none.cpp
	mkdir -p build && HLS_TOP=vadd_none HLS_SRC=src_push/vadd_none.cpp vitis_hls -f hls_ip.tcl > build/hls_vadd_none.log
$(PULL_STAMP): hls_ip.tcl src_push/vadd_pull.cpp
	mkdir -p build && HLS_TOP=vadd_pull HLS_SRC=src_push/vadd_pull.cpp vitis_hls -f hls_ip.tcl > build/hls_vadd_pull.log

bd-overhead: $(OH_STAMPS)
	WCBW_DESIGN=overhead WCBW_VIVADO_DIR=$(CURDIR)/build/vivado_bd_overhead$(PSFX) vivado -mode batch -nojournal \
	  -log build/bd_overhead$(PSFX).log -source bd/wcbw_bd.tcl -tclargs validate $(JOBS) $(WIN_MHZ)

bitstream-overhead: $(OH_STAMPS)
	WCBW_DESIGN=overhead WCBW_VIVADO_DIR=$(CURDIR)/$(OH_VDIR) vivado -mode batch -nojournal \
	  -log build/bitstream_$(OH_BIT).log -source bd/wcbw_bd.tcl -tclargs bitstream $(JOBS) $(WIN_MHZ)
	@grep -E "^(TIMING:|BITSTREAM_OK)" build/bitstream_$(OH_BIT).log || true

host-overhead: $(OH_HOSTS)
host/start_overhead_v1: host/start_overhead_v1.cpp host/overhead_common.h host/pcie_links.h $(IP_STAMP)
	g++ -std=c++17 -O2 -Wall -Wextra -o $@ $< -I$(call DRV,vadd_push)
host/start_overhead_v2: host/start_overhead_v2.cpp host/overhead_common.h host/pcie_links.h
	g++ -std=c++17 -O2 -Wall -Wextra -o $@ $<
host/start_overhead_v3: host/start_overhead_v3.cpp host/overhead_common.h host/pcie_links.h $(PULL_STAMP)
	g++ -std=c++17 -O2 -Wall -Wextra -o $@ $< -I$(call DRV,vadd_pull)

clean-host:
	rm -f host/wcbw_host host/wc_size host/wc_latency host/win_probe host/push_probe $(OH_HOSTS)

clean: clean-host
	rm -rf .Xil
	rm -f vitis_hls.log *.jou *.str vivado*.log

cleanall: clean
	rm -rf build

status-overhead: BIT = $(OH_BIT)
status-overhead: status
status:
	@echo "bitstream: build/bitstreams/$(BIT).bit"
	@if [ -f build/bitstreams/$(BIT).bit ]; then ls -l build/bitstreams/$(BIT).bit; else echo "  (not built yet)"; fi
	@log=build/bitstream_$(BIT).log; \
	 if [ -f $$log ]; then echo "  log: $$log"; \
	   grep -E "^(TIMING:|BITSTREAM_OK|ERROR)" $$log | tail -3 | sed 's/^/  /'; \
	   grep -q "^BITSTREAM_OK" $$log || { grep -q "Waiting for impl_1" $$log && echo "  (build still running or stopped during implementation)"; }; fi
	@echo "  timing must be WNS >= 0 and WHS >= 0 before loading the card"

# ------------------------------------------------------------------ card (root)
program: $(BITFILE)
	sudo env PATH="$$PATH" hw/bringup.sh --bit $(CURDIR)/$(BITFILE) $(BRINGUP_ARGS)

$(BITFILE):
	@echo "ERROR: $(BITFILE) not found -- run: make bitstream"; exit 1

run: host/wcbw_host
	sudo host/wcbw_host $(if $(THREADS),--threads $(THREADS))

win-probe: host/win_probe
	sudo host/win_probe

push-probe: host/push_probe
	sudo host/push_probe

wc-latency: host/wc_latency
	sudo host/wc_latency

restore:
	sudo env PATH="$$PATH" hw/restore.sh

# ------------------------------------------------------------------ kernel-start overhead test (card, root)
program-overhead: $(OH_BITFILE)
	sudo env PATH="$$PATH" hw/bringup.sh --bit $(CURDIR)/$(OH_BITFILE) $(BRINGUP_ARGS)

$(OH_BITFILE):
	@echo "ERROR: $(OH_BITFILE) not found -- run: make bitstream-overhead"; exit 1

run-v1: host/start_overhead_v1
	sudo host/start_overhead_v1
run-v2: host/start_overhead_v2
	sudo host/start_overhead_v2
run-v3: host/start_overhead_v3
	sudo host/start_overhead_v3
compare:
	python3 host/compare_overhead.py $(OH_CSVS)
run-overhead:
	@$(MAKE) --no-print-directory run-v1
	@$(MAKE) --no-print-directory run-v2
	@$(MAKE) --no-print-directory run-v3
	@$(MAKE) --no-print-directory compare
