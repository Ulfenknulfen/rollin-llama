# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# PSRAM pair gate: rl_psram_bridge + rl_psram_ctrl vs two behavioural APS6404L
# models with protocol/timing checkers. Configs: 3 x 40.96 MHz (SC-55), 2 x
# 49.152 MHz (MT-32 family), and a WARM start (chips already in QPI mode with
# live data — a persona switch).
HDL := ../../hdl/card
SRCS := $(HDL)/rl_psram_ctrl.sv $(HDL)/rl_psram_bridge.sv ../models/rl_sim_prims.sv \
        rl_sim_psram.sv rl_sim_psram_pads.sv tb_rl_psram.sv
VL := verilator --binary -j 0 --timing --top-module tb_rl_psram -Wno-fatal

.PHONY: run sweep clean
# Shipping read timing: RD_LAT 3, capture phase 75 deg at 122.88 MHz (1.695 ns)
# and 22.5 deg at 98.304 MHz (0.636 ns); run at both FPGA pad-delay corners of
# the routed build with the chip's full output window (tACLK 5.5 / tKOH 1.5).
SLOW := +dout=2.69 +din=1.04 +taclk=5.5 +tkoh=1.5
FAST := +dout=1.16 +din=0.27 +taclk=5.5 +tkoh=1.5
BSRCS := $(HDL)/rl_psram_ctrl.sv ../models/rl_sim_prims.sv rl_sim_psram.sv rl_sim_psram_pads.sv tb_rl_psram_burst.sv
run: obj_r3/Vtb obj_r2/Vtb obj_warm/Vtb obj_burst/Vtb obj_mu50/Vtb
	./obj_burst/Vtb $(SLOW)
	./obj_burst/Vtb $(FAST)
	./obj_r3/Vtb $(SLOW)
	./obj_r3/Vtb $(FAST)
	./obj_r2/Vtb $(SLOW)
	./obj_r2/Vtb $(FAST)
	./obj_warm/Vtb $(SLOW)
	./obj_mu50/Vtb $(SLOW)
	./obj_mu50/Vtb $(FAST)

obj_r3/Vtb: $(SRCS)
	$(VL) -GR=3 -GPS_HALF_PS=4069 -GCAP_DLY_NS=1.695 -GRD_LAT=3 -Mdir obj_r3 $(SRCS) -o Vtb
obj_r2/Vtb: $(SRCS)
	$(VL) -GR=2 -GPS_HALF_PS=5086 -GCAP_DLY_NS=0.636 -GRD_LAT=3 -Mdir obj_r2 $(SRCS) -o Vtb
# the MU50: 2 x 64.512 MHz (129.024, half 3875 ps), capture 77.143 deg (1.661 ns)
obj_mu50/Vtb: $(SRCS)
	$(VL) -GR=2 -GPS_HALF_PS=3875 -GCAP_DLY_NS=1.661 -GRD_LAT=3 -Mdir obj_mu50 $(SRCS) -o Vtb
obj_burst/Vtb: $(BSRCS)
	verilator --binary -j 0 --timing --top-module tb_rl_psram_burst -Wno-fatal -Mdir obj_burst $(BSRCS) -o Vtb
obj_warm/Vtb: $(SRCS)
	$(VL) -GR=3 -GPS_HALF_PS=4069 -GCAP_DLY_NS=1.695 -GRD_LAT=3 -GWARM=1 -Mdir obj_warm $(SRCS) -o Vtb

# capture phase x RD_LAT x corner map for 122.88 / 98.304 / 81.92 MHz (sweep.py)
sweep:
	for c in "3 4069" "2 5086" "2 6104"; do set -- $$c; for l in 1 2 3; do \
	  $(VL) -GR=$$1 -GPS_HALF_PS=$$2 -GRD_LAT=$$l -Mdir obj_sw_$$2_$$l $(SRCS) -o Vtb >/dev/null || exit 1; done; done
	python3 sweep.py

clean:
	rm -rf obj_r3 obj_r2 obj_warm obj_burst obj_sw_*
