# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# End-to-end WAV renders through the complete card tops (Tier 1: replayer-
# driven MIDI, real bulk-link boot, WAV decoded from the real I2S pins).
# Two-stage: `make data` first, then `make run`.
#
# SC-55 mk1 flavour only; the MT-32/CM-32L WAV renders live in
# sim/cm32ltop's render targets.
#
# `make i2s` is separate and needs no data: a bit-exact loopback through
# rl_i2s_tx and rl_wav_rec (tb_i2s_loop.sv).
HDL  := ../../hdl
CARD := $(HDL)/card
# CPU + PCM engine RTL from the sc55-hdl submodule (override SC55_RTL=...).
SC55_RTL ?= ../../ext/sc55-hdl/rtl

COMMON := ../models/rl_sim_prims.sv ../psram/rl_sim_psram.sv ../psram/rl_sim_psram_pads.sv rl_wav_rec.sv

SC55MK1_SRCS := $(SC55_RTL)/h8532_cpu.sv $(HDL)/h8532/h8532_core.sv \
        $(SC55_RTL)/pcm_engine.sv $(HDL)/pcm/pcm_core.sv \
        $(HDL)/sc55/synth_top_mk1.sv \
        $(CARD)/sc55mk1_cpu_mem.sv $(CARD)/midi_replayer.sv \
        $(CARD)/audio_hash.sv $(CARD)/sc55mk1_core.sv \
        $(CARD)/rl_afifo.sv $(CARD)/rl_bulk_rx.sv $(CARD)/rl_uart.sv $(CARD)/rl_audio_stream.sv $(CARD)/rl_disp_stream.sv $(CARD)/rl_aux_mux.sv \
        $(CARD)/rl_i2s_tx.sv $(CARD)/rl_dac_gain.sv $(CARD)/rl_vol_rom.sv $(CARD)/rl_analog_stage.sv $(CARD)/rl_analog_coef.sv $(CARD)/rl_psram_ctrl.sv $(CARD)/rl_psram_bridge.sv \
        $(CARD)/rl_clkgen.sv $(CARD)/rl_top_sc55mk1.sv \
        $(COMMON) tb_wav_sc55mk1.sv

MIDI_BYTES = $(shell cat midi_bytes.txt 2>/dev/null || echo 0)

.PHONY: run sc55mk1 data i2s clean
run: sc55mk1

sc55mk1: obj_sc55mk1/Vtb
	./obj_sc55mk1/Vtb

data: rom1.hex
	python3 ../../tools/sc55mk1_mkmem.py --roms ../../roms/sc55-mk1 \
	    --ref ../synth/ref_data --piece suite --out . > midi_bytes.txt
	mv sdram_init.mem sdram_sc55mk1.mem
	cat midi_bytes.txt

../../build/data/sc55mk1/rom1.hex: ../../tools/rl_stage_roms.py
	cd ../.. && python3 tools/rl_stage_roms.py

rom1.hex: ../../build/data/sc55mk1/rom1.hex
	cp $< $@

obj_sc55mk1/Vtb: $(SC55MK1_SRCS)
	verilator --binary -j 0 --timing --top-module tb_wav_sc55mk1 \
	    -GMIDI_BYTES=$(MIDI_BYTES) \
	    -I$(HDL)/pcm -Mdir obj_sc55mk1 -Wno-fatal $(SC55MK1_SRCS) -o Vtb

obj_i2s/Vtb: $(CARD)/rl_i2s_tx.sv rl_wav_rec.sv tb_i2s_loop.sv
	verilator --binary -j 0 --timing --top-module tb_i2s_loop \
	    -Mdir obj_i2s -Wno-fatal $^ -o Vtb

i2s: obj_i2s/Vtb
	./obj_i2s/Vtb | tee i2s_loop.log
	@grep -q "I2S-LOOP-PASS" i2s_loop.log

clean:
	rm -rf obj_sc55mk1 obj_i2s i2s_loop.log *.mem *.hex midi_bytes.txt *.wav
