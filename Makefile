# Convenience entry points.  The authoritative flow is `sh verify.sh` and the
# provided `sh run.sh ...`; this Makefile only wraps them.
RTL := rtl/biz_timebase.v rtl/hold_table.v rtl/xfer_table.v rtl/xfer_guard_top.v
TB  := $(RTL) fixture/trace_rom.v sim/tb_xfer_guard.v

.PHONY: all verify sim compile replay synth clean

all: verify

compile:
	iverilog -g2005 -Wall -o build/tb_xfer.vvp $(TB)

sim: compile
	@for s in 1 2 3 4 5 6 7; do \
	  vvp build/tb_xfer.vvp +SCEN=$$s > build/sim/scen$$s.log 2>&1 || exit 1; \
	  grep -q "RESULT PASS" build/sim/scen$$s.log; \
	  echo "scenario $$s PASS"; \
	done

replay:
	sh run.sh replay normal
	sh run.sh replay boundary

synth:
	sh run.sh synth xfer_guard_top $(RTL)

verify:
	sh verify.sh

clean:
	rm -rf build
