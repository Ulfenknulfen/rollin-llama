# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# Display stream gate: rl_disp_stream + rl_audio_stream -> rl_aux_mux -> rl_uart,
# decoded at the pin. Both persona clocks at the card's 4.096 Mbaud, plus an
# overrun config (a 100-write burst into the 64-deep FIFO).
HDL := ../../hdl/card

SRCS := $(HDL)/rl_afifo.sv $(HDL)/rl_audio_stream.sv $(HDL)/rl_disp_stream.sv \
        $(HDL)/rl_aux_mux.sv $(HDL)/rl_uart.sv tb_rl_disp_stream.sv

VL := verilator --binary -j 0 --timing --top-module tb_rl_disp_stream -Wno-fatal

.PHONY: run clean
run: obj_40/Vtb obj_49/Vtb obj_ovr/Vtb
	./obj_40/Vtb
	./obj_49/Vtb
	./obj_ovr/Vtb

obj_40/Vtb: $(SRCS)
	$(VL) -GCLK_HZ=40960000 -Mdir obj_40 $(SRCS) -o Vtb

obj_49/Vtb: $(SRCS)
	$(VL) -GCLK_HZ=49152000 -Mdir obj_49 $(SRCS) -o Vtb

obj_ovr/Vtb: $(SRCS)
	$(VL) -GCLK_HZ=40960000 -GEXPECT_OVERRUN=1 -Mdir obj_ovr $(SRCS) -o Vtb

clean:
	rm -rf obj_40 obj_49 obj_ovr
