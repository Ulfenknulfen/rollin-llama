# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# Audio capture stream gate: rl_audio_stream + rl_uart decoded at the pin.
# Three configs: both persona UART clocks at the card's 4.096 Mbaud, and a
# deliberately too-slow link (1 Mbaud < the 128 KB/s audio rate) that must
# overrun visibly and keep every packet/hash consistent while it does.
HDL := ../../hdl/card

SRCS := $(HDL)/rl_afifo.sv $(HDL)/rl_audio_stream.sv $(HDL)/rl_uart.sv tb_rl_audio_stream.sv

VL := verilator --binary -j 0 --timing --top-module tb_rl_audio_stream -Wno-fatal

.PHONY: run clean
run: obj_40/Vtb obj_49/Vtb obj_ovr/Vtb
	./obj_40/Vtb
	./obj_49/Vtb
	./obj_ovr/Vtb

obj_40/Vtb: $(SRCS)
	$(VL) -GCLK_HZ=40960000 -GBAUD=4096000 -Mdir obj_40 $(SRCS) -o Vtb

obj_49/Vtb: $(SRCS)
	$(VL) -GCLK_HZ=49152000 -GBAUD=4096000 -Mdir obj_49 $(SRCS) -o Vtb

obj_ovr/Vtb: $(SRCS)
	$(VL) -GCLK_HZ=49152000 -GBAUD=1000000 -GEXPECT_OVERRUN=1 -Mdir obj_ovr $(SRCS) -o Vtb

clean:
	rm -rf obj_40 obj_49 obj_ovr
