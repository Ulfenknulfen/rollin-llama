# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# DAC volume stage gate: rl_dac_gain + rl_vol_rom + rl_i2s_tx decoded at the
# I2S pins. Three configs: the 24.576 MHz / BCLK_DIV 12 transmitter (sc55mk1,
# mt32, cm32l) with clk_sys 40.96 and 49.152 MHz, and the sc55mk2's
# 8.4745 MHz clk_aud / BCLK_DIV 4 transmitter.
HDL := ../../hdl/card

SRCS := $(HDL)/rl_vol_rom.sv $(HDL)/rl_dac_gain.sv $(HDL)/rl_i2s_tx.sv tb_rl_dac_gain.sv

VL := verilator --binary -j 0 --timing --top-module tb_rl_dac_gain -Wno-fatal

.PHONY: run table clean
run: table obj_40/Vtb obj_49/Vtb obj_mk2/Vtb
	./obj_40/Vtb
	./obj_49/Vtb
	./obj_mk2/Vtb

# the checked-in ROM must match the generator
table:
	python3 ../../tools/rl_mkvol.py --check

obj_40/Vtb: $(SRCS)
	$(VL) -GCLK_HZ=24576000 -GBCLK_DIV=12 -GSYS_HZ=40960000 -Mdir obj_40 $(SRCS) -o Vtb

obj_49/Vtb: $(SRCS)
	$(VL) -GCLK_HZ=24576000 -GBCLK_DIV=12 -GSYS_HZ=49152000 -Mdir obj_49 $(SRCS) -o Vtb

obj_mk2/Vtb: $(SRCS)
	$(VL) -GCLK_HZ=8474483 -GBCLK_DIV=4 -GSYS_HZ=40960000 -Mdir obj_mk2 $(SRCS) -o Vtb

clean:
	rm -rf obj_40 obj_49 obj_mk2
