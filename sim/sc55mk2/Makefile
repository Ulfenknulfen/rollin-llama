# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# sc55mk2 board-level directed sim: sc55mk2_core (the exact silicon module) + C++ memory model
HDL := ../../hdl
BRD := $(HDL)/card
# The three processor cores come from the sc55-hdl submodule (override
# SC55_RTL=...), behind the in-repo rename shims.
SC55_RTL ?= ../../ext/sc55-hdl/rtl

SRCS := $(SC55_RTL)/h8532_cpu.sv $(HDL)/h8532/h8532_core.sv \
        $(SC55_RTL)/pcm_engine.sv $(HDL)/pcm/pcm_core.sv \
        $(SC55_RTL)/sm37450_cpu.sv $(HDL)/sm37450/sm37450_core.sv \
        $(HDL)/sc55/synth_top_mk2.sv \
        $(BRD)/sc55mk2_cpu_mem.sv $(BRD)/midi_replayer_smc.sv \
        $(BRD)/audio_hash.sv $(BRD)/sc55mk2_core.sv

# Core gate (tb_sc55mk2.cpp): sc55mk2_core against a C++ memory model,
# playing midi_mk2.mem. Needs `make data` for rom1.hex and rom_sm.mem.
# RL_RDLAT=n sets the model's read latency in cycles (default 8).
.PHONY: run
run: obj_sc55mk2/tb_sc55mk2 rom1.hex rom_sm.mem
	./obj_sc55mk2/tb_sc55mk2

obj_sc55mk2/tb_sc55mk2: $(SRCS) tb_sc55mk2.cpp
	verilator --cc --exe --build -j 0 -I$(HDL)/pcm --top-module sc55mk2_core \
	    -Mdir obj_sc55mk2 -Wno-fatal -CFLAGS "-std=c++20 -O2" \
	    $(SRCS) tb_sc55mk2.cpp -o tb_sc55mk2

# Card-top acceptance gate (tb_rl_top_sc55mk2.sv).
# `make data` builds the gitignored inputs: rom1.hex + rom_sm.mem
# (tools/rl_stage_roms.py from roms/sc55-mk2) and sdram_mk2.mem
# (tools/rl_mk2_simmem.py from roms/sc55-mk2). midi_mk2.mem (352 bytes, one
# hex byte per line) is the recorded acceptance pack and is tracked; a fresh
# pack (tools/rl_mid2pack.py --mem) plays but breaks the recorded goldens.
CARD_SRCS := $(SRCS) \
        $(BRD)/rl_afifo.sv $(BRD)/rl_bulk_rx.sv $(BRD)/rl_uart.sv $(BRD)/rl_audio_stream.sv $(BRD)/rl_disp_stream.sv $(BRD)/rl_aux_mux.sv \
        $(BRD)/rl_i2s_tx.sv $(BRD)/rl_dac_gain.sv $(BRD)/rl_vol_rom.sv $(BRD)/rl_analog_stage.sv $(BRD)/rl_analog_coef.sv $(BRD)/rl_psram_ctrl.sv $(BRD)/rl_psram_bridge.sv \
        $(BRD)/rl_clkgen.sv $(BRD)/rl_top_sc55mk2.sv \
        ../models/rl_sim_prims.sv ../models/rl_disp_mon.sv ../psram/rl_sim_psram.sv ../psram/rl_sim_psram_pads.sv \
        tb_rl_top_sc55mk2.sv

.PHONY: run_card data displog
run_card: obj_card/Vtb
	./obj_card/Vtb

data: rom1.hex rom_sm.mem sdram_mk2.mem

../../build/data/sc55mk2/rom1.hex ../../build/data/sc55mk2/rom_sm.mem: \
		../../tools/rl_stage_roms.py
	cd ../.. && python3 tools/rl_stage_roms.py

rom1.hex: ../../build/data/sc55mk2/rom1.hex
	cp $< $@

rom_sm.mem: ../../build/data/sc55mk2/rom_sm.mem
	cp $< $@

sdram_mk2.mem:
	python3 ../../tools/rl_mk2_simmem.py ../../roms/sc55-mk2 $@

obj_card/Vtb: $(CARD_SRCS)
	verilator --binary -j 0 --timing --top-module tb_rl_top_sc55mk2 \
	    -GMIDI_BYTES=352 -I$(HDL)/pcm -Mdir obj_card -Wno-fatal $(CARD_SRCS) -o Vtb

# Display-write census (rl_disp_mon, +displog): own object dir.
obj_disp/Vtb: $(CARD_SRCS)
	verilator --binary -j 0 --timing --top-module tb_rl_top_sc55mk2 \
	    -GMIDI_BYTES=352 -I$(HDL)/pcm -Mdir obj_disp -Wno-fatal $(CARD_SRCS) -o Vtb
displog: obj_disp/Vtb
	./obj_disp/Vtb +displog=disp_sc55mk2.log 2>&1 | tee displog_run.log | grep -E "DISPMON|PASS|FAIL|TIMEOUT"

.PHONY: clean
# midi_mk2.mem stays: it is the tracked acceptance pack
clean:
	rm -rf obj_sc55mk2 obj_card obj_disp disp_sc55mk2.log displog_run.log rom1.hex rom_sm.mem sdram_mk2.mem
