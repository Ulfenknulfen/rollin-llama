# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# Directed check: ROM-cache tag stays the fill_p1 address if pm_addr moves.
HDL := ../../hdl
SC55_RTL ?= ../../ext/sc55-hdl/rtl

SRCS := $(SC55_RTL)/sm37450_cpu.sv $(HDL)/sm37450/sm37450_core.sv \
        tb_rom_fill.sv

.PHONY: run clean
run: obj_fill/Vtb
	./obj_fill/Vtb

obj_fill/Vtb: $(SRCS)
	verilator --binary -j 0 --timing --top-module tb_rom_fill --public \
	    -Mdir obj_fill -Wno-fatal $(SRCS) -o Vtb

clean:
	rm -rf obj_fill
