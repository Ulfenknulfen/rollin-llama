# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# Vintage output stage gate: rl_analog_stage + rl_analog_coef against the
# generator's integer model (tools/rl_mkanalog.py --golden), one build per
# persona (its coefficient set and frame length: 768 clocks at 24.576 MHz
# for mt32/cm32l/sc55mk1, 256 for the sc55mk2's 8.4745 MHz clk_aud).
# The golden vectors model the checked-in table, so run needs numpy only.
# table refits the coefficients (numpy + scipy) and compares the result with
# the checked-in table; the fit depends on the numpy and scipy versions.
HDL    := ../../hdl/card
PYTHON ?= python3

SRCS := $(HDL)/rl_analog_coef.sv $(HDL)/rl_analog_stage.sv tb_rl_analog_stage.sv
VL   := verilator --binary -j 0 --timing --top-module tb_rl_analog_stage -Wno-fatal

.PHONY: run table golden clean
run: golden obj_mt32/Vtb obj_cm32l/Vtb obj_mk1/Vtb obj_mk2/Vtb
	./obj_mt32/Vtb
	./obj_cm32l/Vtb
	./obj_mk1/Vtb
	./obj_mk2/Vtb

table:
	$(PYTHON) ../../tools/rl_mkanalog.py --check

golden:
	$(PYTHON) ../../tools/rl_mkanalog.py --golden golden

obj_mt32/Vtb: $(SRCS)
	$(VL) -GPERSONA='"mt32"' -GFRAME_CLKS=768 -Mdir obj_mt32 $(SRCS) -o Vtb
obj_cm32l/Vtb: $(SRCS)
	$(VL) -GPERSONA='"cm32l"' -GFRAME_CLKS=768 -Mdir obj_cm32l $(SRCS) -o Vtb
obj_mk1/Vtb: $(SRCS)
	$(VL) -GPERSONA='"sc55mk1"' -GFRAME_CLKS=768 -Mdir obj_mk1 $(SRCS) -o Vtb
obj_mk2/Vtb: $(SRCS)
	$(VL) -GPERSONA='"sc55mk2"' -GFRAME_CLKS=256 -Mdir obj_mk2 $(SRCS) -o Vtb

clean:
	rm -rf obj_mt32 obj_cm32l obj_mk1 obj_mk2
