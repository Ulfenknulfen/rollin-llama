# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# Directed MIDI FIFO overflow: 8192+1 on the 8K FIFOs, 65-beat burst on the LA mq.
HDL := ../../hdl
SC55_RTL ?= ../../ext/sc55-hdl/rtl

H8_SRCS := $(SC55_RTL)/h8532_cpu.sv $(HDL)/h8532/h8532_core.sv tb_h8_fifo.sv
UF_SRCS := $(SC55_RTL)/h8532_cpu.sv $(HDL)/h8532/h8532_core.sv \
           $(SC55_RTL)/pcm_engine.sv $(HDL)/pcm/pcm_core.sv \
           $(SC55_RTL)/sm37450_cpu.sv $(HDL)/sm37450/sm37450_core.sv \
           $(HDL)/sc55/synth_top_mk2.sv tb_ufifo.sv

.PHONY: run h8 ufifo mq clean
run: h8 ufifo mq

h8: obj_h8/Vtb
	./obj_h8/Vtb

ufifo: obj_uf/Vtb
	./obj_uf/Vtb

mq: obj_mq/Vtb
	./obj_mq/Vtb

obj_h8/Vtb: $(H8_SRCS)
	verilator --binary -j 0 --timing --top-module tb_h8_fifo --public \
	    -Mdir obj_h8 -Wno-fatal $(H8_SRCS) -o Vtb

obj_uf/Vtb: $(UF_SRCS)
	verilator --binary -j 0 --timing --top-module tb_ufifo --public \
	    -I$(HDL)/pcm -Mdir obj_uf -Wno-fatal $(UF_SRCS) -o Vtb

obj_mq/Vtb: tb_mq_drop.sv
	verilator --binary -j 0 --timing --top-module tb_mq_drop \
	    -Mdir obj_mq -Wno-fatal tb_mq_drop.sv -o Vtb

clean:
	rm -rf obj_h8 obj_uf obj_mq
