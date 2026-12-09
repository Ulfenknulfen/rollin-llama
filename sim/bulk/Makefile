# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# Bulk-link receiver unit test: rl_bulk_rx + rl_afifo vs master/core BFMs
HDL := ../../hdl/card

SRCS := $(HDL)/rl_afifo.sv $(HDL)/rl_bulk_rx.sv tb_rl_bulk_rx.sv

.PHONY: run clean
run: obj_bulk/Vtb
	./obj_bulk/Vtb

obj_bulk/Vtb: $(SRCS)
	verilator --binary -j 0 --timing --top-module tb_rl_bulk_rx \
	    -Mdir obj_bulk -Wno-fatal $(SRCS) -o Vtb

clean:
	rm -rf obj_bulk
