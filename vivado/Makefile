# Vivado flow for hello_world_wc_to_fpga: CPU write-combining pushes through BAR0 into vadd_push.
#   XDMA bridge (Gen3 x16) -> hub -> push windows 0/1 -> vadd_push -> out to host memory (slave bridge), + CMS
# `make` alone prints the help below.
JOBS    ?= 4
WIN_MHZ ?= 200
KERNEL_MHZ ?=
OUT     ?= results
# KERNEL_MHZ=300: vadd_push on a 300 MHz clock (Vitis U55C kernel clock); empty = window clock (200 MHz)
export WCBW_KERNEL_MHZ := $(KERNEL_MHZ)
export WCBW_DESIGN     := vadd_push

BIT      = wcbw_vadd_push
BITFILE  = build/bitstreams/$(BIT).bit
VDIR     = build/vivado_vadd_push
IP_STAMP = build/hls_vadd_push/sol/impl/ip/component.xml
CSV      = $(OUT)/pcie_bw_vivado_vadd_push.csv

define HELP_TEXT
Vivado flow: CPU write-combining pushes through BAR0 -> hub -> push windows 0/1 -> vadd_push.

Build (no root):
  make all              bitstream + host
  make ip               HLS: export vadd_push (src_push/push_kernels.cpp) as Vivado IP        (~2 min)
  make bd               build + validate the block design only -> build/addr_map_$(BIT).txt    (~5 min)
  make bitstream        synthesis + implementation -> $(BITFILE)      (hours)
  make host             host program -> host/wcbw_host
  make status           bitstream present? timing (WNS / WHS) of the last build
  make clean            remove the host binary, tool logs and .Xil scratch (keeps build/ and the bitstream)
  make cleanall         clean + remove build/ entirely, INCLUDING the bitstream (hours to rebuild);
                        results/ is kept

Run on the card (asks for sudo; takes the card away from XRT until `make restore`):
  make program          load $(BITFILE) over JTAG + prepare the device   (hw/bringup.sh)
                        BAR0 not placed -> sudo reboot, then: make program BRINGUP_ARGS=--no-program
  make run              measure vadd_push -> $(CSV)
  make restore          give the card back to XRT   (hw/restore.sh)

Variables (current):  JOBS=$(JOBS)  WIN_MHZ=$(WIN_MHZ)  KERNEL_MHZ=$(or $(KERNEL_MHZ),<window clock>)
                      OUT=$(OUT)  RUN_ARGS=$(RUN_ARGS)  BRINGUP_ARGS=$(BRINGUP_ARGS)
  RUN_ARGS examples:  "-m 64" (max 64 MiB per buffer)  "-n 50" (50 timed iterations)  "--chunk 8192"

Typical session:
  make all && make program && make run && make restore
endef
export HELP_TEXT

.DEFAULT_GOAL := help
.PHONY: help all ip bd bitstream host clean-host clean cleanall status program run restore

help:
	@printf '%s\n' "$$HELP_TEXT"

all: bitstream host

# ------------------------------------------------------------------ build
ip: $(IP_STAMP)
$(IP_STAMP): hls_ip.tcl src_push/push_kernels.cpp
	mkdir -p build && vitis_hls -f hls_ip.tcl > build/hls_vadd_push.log

bd: $(IP_STAMP)
	WCBW_VIVADO_DIR=$(CURDIR)/build/vivado_bd_vadd_push vivado -mode batch -nojournal -log build/bd_vadd_push.log \
	  -source bd/wcbw_bd.tcl -tclargs validate $(JOBS) $(WIN_MHZ)

bitstream: $(IP_STAMP)
	WCBW_VIVADO_DIR=$(CURDIR)/$(VDIR) vivado -mode batch -nojournal -log build/bitstream_$(BIT).log \
	  -source bd/wcbw_bd.tcl -tclargs bitstream $(JOBS) $(WIN_MHZ)
	@grep -E "^(TIMING:|BITSTREAM_OK)" build/bitstream_$(BIT).log || true

host: host/wcbw_host
host/wcbw_host: host/wcbw_host.cpp $(IP_STAMP)
	g++ -std=c++17 -O2 -Wall -o $@ $< -Ibuild/hls_vadd_push/sol/impl/misc/drivers/vadd_push_v1_0/src

clean-host:
	rm -f host/wcbw_host

clean: clean-host
	rm -rf .Xil
	rm -f vitis_hls.log *.jou *.str vivado*.log

cleanall: clean
	rm -rf build

status:
	@echo "bitstream: $(BITFILE)"
	@if [ -f $(BITFILE) ]; then ls -l $(BITFILE); else echo "  (not built yet: make bitstream)"; fi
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
	sudo host/wcbw_host -o $(OUT) $(RUN_ARGS)

restore:
	sudo env PATH="$$PATH" hw/restore.sh
