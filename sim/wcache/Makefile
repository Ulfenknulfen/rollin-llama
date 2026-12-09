# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# Directed check: one wave-cache miss must not also count as a hit.
HDL := ../../hdl
BRD := $(HDL)/card
SC55_RTL ?= ../../ext/sc55-hdl/rtl

SRCS := $(SC55_RTL)/h8532_cpu.sv $(HDL)/h8532/h8532_core.sv \
        $(SC55_RTL)/pcm_engine.sv $(HDL)/pcm/pcm_core.sv \
        $(HDL)/sc55/synth_top_mk1.sv \
        $(BRD)/sc55mk1_cpu_mem.sv $(BRD)/midi_replayer.sv \
        $(BRD)/audio_hash.sv $(BRD)/sc55mk1_core.sv \
        tb_wv_hit.sv

.PHONY: run clean
run: obj_wv/Vtb
	./obj_wv/Vtb

obj_wv/Vtb: $(SRCS)
	verilator --binary -j 0 --timing --top-module tb_wv_hit \
	    -I$(HDL)/pcm --public -Mdir obj_wv -Wno-fatal $(SRCS) -o Vtb

clean:
	rm -rf obj_wv
