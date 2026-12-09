# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# SC-55 card-top acceptance gate: the whole production shell at the pins.
# Data: waves+rom2 preloaded into the PSRAM pair ($readmemh); the midi-pack
# and piece-select pushed over the real bulk-link pins by the tb BFM.
#
# REF holds the test pieces, one <piece>/midi.bin each (tracked in git).
HDL  := ../../hdl
CARD := $(HDL)/card
ROMS := ../../roms/sc55-mk1
REF  := ../synth/ref_data

# The H8/532 CPU and PCM engine RTL comes from the sc55-hdl submodule
# (override SC55_RTL=...).
SC55_RTL ?= ../../ext/sc55-hdl/rtl

SRCS := $(SC55_RTL)/h8532_cpu.sv $(HDL)/h8532/h8532_core.sv \
        $(SC55_RTL)/pcm_engine.sv $(HDL)/pcm/pcm_core.sv \
        $(HDL)/sc55/synth_top_mk1.sv \
        $(CARD)/sc55mk1_cpu_mem.sv $(CARD)/midi_replayer.sv \
        $(CARD)/audio_hash.sv $(CARD)/sc55mk1_core.sv \
        $(CARD)/rl_afifo.sv $(CARD)/rl_bulk_rx.sv $(CARD)/rl_uart.sv $(CARD)/rl_audio_stream.sv $(CARD)/rl_disp_stream.sv $(CARD)/rl_aux_mux.sv \
        $(CARD)/rl_i2s_tx.sv $(CARD)/rl_dac_gain.sv $(CARD)/rl_vol_rom.sv $(CARD)/rl_analog_stage.sv $(CARD)/rl_analog_coef.sv $(CARD)/rl_psram_ctrl.sv $(CARD)/rl_psram_bridge.sv \
        $(CARD)/rl_clkgen.sv $(CARD)/rl_top_sc55mk1.sv \
        ../models/rl_sim_prims.sv ../models/rl_disp_mon.sv ../psram/rl_sim_psram.sv ../psram/rl_sim_psram_pads.sv \
        tb_rl_top_sc55mk1.sv

MIDI_BYTES = $(shell cat midi_bytes.txt 2>/dev/null || echo 0)

.PHONY: run data clean displog
run: obj_top/Vtb
	cd . && ./obj_top/Vtb

data: sdram_init.mem rom1.hex

# --pack also writes sdram_init_pack.mem (image + the five short piece packs),
# the rl_mkflash.py --sc55mk1-sdram input
sdram_init.mem: ../../tools/sc55mk1_mkmem.py
	python3 ../../tools/sc55mk1_mkmem.py --roms $(ROMS) --ref $(REF) \
	    --piece chord --out . --pack > midi_bytes.txt
	cat midi_bytes.txt

../../build/data/sc55mk1/rom1.hex: ../../tools/rl_stage_roms.py
	cd ../.. && python3 tools/rl_stage_roms.py

rom1.hex: ../../build/data/sc55mk1/rom1.hex
	cp $< $@

obj_top/Vtb: $(SRCS) sdram_init.mem rom1.hex
	verilator --binary -j 0 --timing --top-module tb_rl_top_sc55mk1 \
	    -GMIDI_BYTES=$(MIDI_BYTES) \
	    -I$(HDL)/pcm -Mdir obj_top -Wno-fatal $(SRCS) -o Vtb

# Display-write census (rl_disp_mon, +displog): own object dir.
obj_disp/Vtb: $(SRCS) sdram_init.mem rom1.hex
	verilator --binary -j 0 --timing --top-module tb_rl_top_sc55mk1 \
	    -GMIDI_BYTES=$(MIDI_BYTES) \
	    -I$(HDL)/pcm -Mdir obj_disp -Wno-fatal $(SRCS) -o Vtb
displog: obj_disp/Vtb
	./obj_disp/Vtb +displog=disp_sc55mk1.log 2>&1 | tee displog_run.log | grep -E "DISPMON|PASS|FAIL|TIMEOUT"

clean:
	rm -rf obj_top obj_disp disp_sc55mk1.log displog_run.log sdram_init.mem sdram_init_pack.mem midi_chord.mem midi_bytes.txt rom1.hex
