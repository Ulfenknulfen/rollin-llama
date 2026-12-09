# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# Tier-2 live-MIDI end-to-end: scheduled MIDI bytes on the real uart_rx pin,
# WAV off the real I2S pins, LIVE mode (sel bit 4).
# Two-stage: `make data` first, then `make run` (a 10 s test tune) or
# `make song-data song` (a whole song, see the end of this file).
#
# SC-55 mk1 flavours only; the MT-32/CM-32L renders live in sim/cm32ltop
# (render rig) and sim/mt32top.
HDL  := ../../hdl
CARD := $(HDL)/card
# CPU + PCM engine RTL from the sc55-hdl submodule (override SC55_RTL=...).
SC55_RTL ?= ../../ext/sc55-hdl/rtl

COMMON := ../models/rl_sim_prims.sv ../psram/rl_sim_psram.sv ../psram/rl_sim_psram_pads.sv ../wav/rl_wav_rec.sv

SC55MK1_SRCS := $(SC55_RTL)/h8532_cpu.sv $(HDL)/h8532/h8532_core.sv \
        $(SC55_RTL)/pcm_engine.sv $(HDL)/pcm/pcm_core.sv \
        $(HDL)/sc55/synth_top_mk1.sv \
        $(CARD)/sc55mk1_cpu_mem.sv $(CARD)/midi_replayer.sv \
        $(CARD)/audio_hash.sv $(CARD)/sc55mk1_core.sv \
        $(CARD)/rl_afifo.sv $(CARD)/rl_bulk_rx.sv $(CARD)/rl_uart.sv $(CARD)/rl_audio_stream.sv $(CARD)/rl_disp_stream.sv $(CARD)/rl_aux_mux.sv \
        $(CARD)/rl_i2s_tx.sv $(CARD)/rl_dac_gain.sv $(CARD)/rl_vol_rom.sv $(CARD)/rl_analog_stage.sv $(CARD)/rl_analog_coef.sv $(CARD)/rl_psram_ctrl.sv $(CARD)/rl_psram_bridge.sv \
        $(CARD)/rl_clkgen.sv $(CARD)/rl_top_sc55mk1.sv \
        $(COMMON) tb_live_sc55mk1.sv

.PHONY: run sc55mk1 data clean
run: sc55mk1

sc55mk1: obj_sc55mk1/Vtb
	./obj_sc55mk1/Vtb

data: rom1.hex
	python3 ../../tools/sc55mk1_mkmem.py --roms ../../roms/sc55-mk1 \
	    --ref ../synth/ref_data --piece chord --out . > /dev/null
	mv sdram_init.mem sdram_sc55mk1.mem

../../build/data/sc55mk1/rom1.hex: ../../tools/rl_stage_roms.py
	cd ../.. && python3 tools/rl_stage_roms.py

rom1.hex: ../../build/data/sc55mk1/rom1.hex
	cp $< $@

obj_sc55mk1/Vtb: $(SC55MK1_SRCS)
	verilator --binary -j 0 --timing --top-module tb_live_sc55mk1 \
	    -I$(HDL)/pcm -Mdir obj_sc55mk1 -Wno-fatal $(SC55MK1_SRCS) -o Vtb

clean:
	rm -rf obj_sc55mk1 obj_song *.mem *.hex *.wav song.bin

# Full-song live render: a whole MIDI pack sent over the uart_rx pin at the
# times its steps give, recorded to sc55mk1_song.wav. PIECE names a pack
# under ../synth/ref_data (default suite, about 90 s). MID=file.mid converts
# a Standard MIDI File with rl_mid2pack.py instead. Needs `make data` first.
PIECE ?= suite
MID   ?=

.PHONY: song song-data
song-data:
ifneq ($(MID),)
	python3 ../../tools/rl_mid2pack.py "$(MID)" song.bin --mem midi_song.mem --stats
else
	python3 -c 'import sys; d = open(sys.argv[1], "rb").read(); \
	    open("midi_song.mem", "w").writelines(f"{b:02x}\n" for b in d)' \
	    ../synth/ref_data/$(PIECE)/midi.bin
endif

SONG_SRCS := $(filter-out tb_live_sc55mk1.sv,$(SC55MK1_SRCS)) tb_live_song.sv
obj_song/Vtb: $(SONG_SRCS)
	verilator --binary -j 0 --timing --top-module tb_live_song \
	    -I$(HDL)/pcm -Mdir obj_song -Wno-fatal $(SONG_SRCS) -o Vtb

song: obj_song/Vtb
	./obj_song/Vtb +bytes=$$(( $$(wc -l < midi_song.mem) ))
