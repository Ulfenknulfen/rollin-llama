# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# Card service UART unit test: 4.096 Mbaud at both persona clocks, and 1 Mbaud
# at 36.864 / 49.152 MHz, which the fractional-N accumulator has to dither.
HDL := ../../hdl/card

SRCS := $(HDL)/rl_uart.sv tb_rl_uart.sv

.PHONY: run clean
run: obj_36/Vtb obj_49/Vtb obj_40h/Vtb obj_49h/Vtb
	./obj_36/Vtb
	./obj_49/Vtb
	./obj_40h/Vtb
	./obj_49h/Vtb

# the card's 4.096 Mbaud link at both persona clocks (RX margin: 10 / 12 clks per bit)
obj_40h/Vtb: $(SRCS)
	verilator --binary -j 0 --timing --top-module tb_rl_uart \
	    -GCLK_HZ=40960000 -GBAUD=4096000 -Mdir obj_40h -Wno-fatal $(SRCS) -o Vtb

obj_49h/Vtb: $(SRCS)
	verilator --binary -j 0 --timing --top-module tb_rl_uart \
	    -GCLK_HZ=49152000 -GBAUD=4096000 -Mdir obj_49h -Wno-fatal $(SRCS) -o Vtb

# 1 Mbaud: not an integer number of clocks per bit at either clock
obj_36/Vtb: $(SRCS)
	verilator --binary -j 0 --timing --top-module tb_rl_uart \
	    -GCLK_HZ=36864000 -Mdir obj_36 -Wno-fatal $(SRCS) -o Vtb

obj_49/Vtb: $(SRCS)
	verilator --binary -j 0 --timing --top-module tb_rl_uart \
	    -GCLK_HZ=49152000 -Mdir obj_49 -Wno-fatal $(SRCS) -o Vtb

clean:
	rm -rf obj_36 obj_49 obj_40h obj_49h
