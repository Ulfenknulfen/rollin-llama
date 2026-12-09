# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# sc55mk1 board-level directed sim: sc55mk1_core (the exact silicon module) + C++ memory model
#
#   make -j5 run      the five short pieces, about 1 min each
#   make run-suite    piece 5, the long suite piece, about 8 min
#   make run-N        one piece; its output goes to pieceN.log
HDL := ../../hdl
BRD := $(HDL)/card
ROMS := ../../roms/sc55-mk1
REF  := ../synth/ref_data

# CPU + PCM engine RTL from the sc55-hdl submodule (override SC55_RTL=...),
# behind the in-repo rename shims.
SC55_RTL ?= ../../ext/sc55-hdl/rtl

SRCS := $(SC55_RTL)/h8532_cpu.sv $(HDL)/h8532/h8532_core.sv \
        $(SC55_RTL)/pcm_engine.sv $(HDL)/pcm/pcm_core.sv \
        $(HDL)/sc55/synth_top_mk1.sv \
        $(BRD)/sc55mk1_cpu_mem.sv $(BRD)/midi_replayer.sv \
        $(BRD)/audio_hash.sv $(BRD)/sc55mk1_core.sv

PIECES ?= 0 1 2 3 4

.PHONY: tb_sc55mk1 run run-suite clean
tb_sc55mk1: obj_sc55mk1/tb_sc55mk1

obj_sc55mk1/tb_sc55mk1: $(SRCS) tb_sc55mk1.cpp
	verilator --cc --exe --build -j 0 -I$(HDL)/pcm --top-module sc55mk1_core \
	    -Mdir obj_sc55mk1 -Wno-fatal -CFLAGS "-std=c++20 -O2" \
	    $(SRCS) tb_sc55mk1.cpp -o tb_sc55mk1

run: $(PIECES:%=run-%)
run-suite: run-5

run-%: obj_sc55mk1/tb_sc55mk1
	@./obj_sc55mk1/tb_sc55mk1 $(ROMS) $(REF) $* > piece$*.log 2>&1; \
	    status=$$?; grep -E "MATCH|SIM-PASS|SIM-FAIL" piece$*.log; exit $$status

clean:
	rm -rf obj_sc55mk1 piece*.log
