# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# GS2K card-top gate: rl_top_gs2k at the pins (clkgen sim primitives,
# rl_bulk_rx, the PSRAM bridge and controller, gs2k_core, the 48 kHz audio
# path, rl_uart) against the two PSRAM models preloaded with the GS2K sample
# pack. The register writes come from the firmware's synth control
# (fw/rp2040/core/synth_ctl.c) run on the host over song.sched, and go over
# the bulk-link pins at their times. The tb hashes the first 4800 output
# frames (100 ms) and compares the hash with the one recorded below.
#
#   make data      pack.mem from samples.bin, regs.txt from ctl.bin + song.sched
#   make run       the gate, gs2k at PSRAM base 0, then the retrigger check
#   make run-base  song.sched with gs2k at its resident-map base (0x3E = 62)
#   make retrigger the retrigger check alone: one note keyed twice on the
#                  same slot (retrigger.sched); the second voice must start
#                  like the first, with nothing left over from the voice that
#                  played the slot before
#   make record    run without the hash check and print the hash
#   make clean
#
# The inputs come from the GS2K pack, which tools/gs2k_pack.mjs builds from
# your MU2000 ROMs (make -C ../.. gs2k-pack). pack.mem and regs.txt are
# derived from ROM data: they are gitignored and never committed.
#
# GS2K_HASH is a regression baseline. It records what the current RTL puts
# out for this song, not a reference from the original instrument. A change
# to the engine, the effects or synth_ctl.c that changes the sound changes
# it: listen (make listen) before you record a new one.
HDL  := ../../hdl
CARD := $(HDL)/card
GS2K := $(HDL)/gs2k
PACK ?= ../../build/data/gs2k
CORE := ../../fw/rp2040/core

GS2K_HASH := b278f94932545122

SRCS := $(GS2K)/gs_blocks_f.sv $(GS2K)/gs_pitch.sv $(GS2K)/gs_exp2.sv $(GS2K)/gs_interp.sv $(GS2K)/gs_fetch_p.sv $(GS2K)/gs_engine_p.sv $(GS2K)/gs_meg.sv \
        $(CARD)/audio_hash.sv $(CARD)/gs2k_core.sv \
        $(CARD)/rl_afifo.sv $(CARD)/rl_bulk_rx.sv $(CARD)/rl_uart.sv $(CARD)/rl_audio_stream.sv \
        $(CARD)/rl_i2s_tx.sv $(CARD)/rl_dac_gain.sv $(CARD)/rl_vol_rom.sv $(CARD)/rl_psram_ctrl.sv $(CARD)/rl_psram_bridge.sv \
        $(CARD)/rl_clkgen.sv $(CARD)/rl_top_gs2k.sv \
        ../models/rl_sim_prims.sv ../psram/rl_sim_psram.sv ../psram/rl_sim_psram_pads.sv \
        tb_rl_top_gs2k.sv
VFLAGS := --binary -j 0 --timing --top-module tb_rl_top_gs2k -Wno-fatal -Wno-WIDTH -Wno-UNUSED

.PHONY: data tables run run-base retrigger record listen clean
# pipefail: the sim's exit status survives `| tail`
SHELL := /bin/bash
.SHELLFLAGS := -o pipefail -c

data: pack.mem regs.txt

pack.mem: $(PACK)/samples.bin ../../tools/gs2k_simmem.py
	python3 ../../tools/gs2k_simmem.py $< $@

host_synth_ctl: ../rp2040/host_synth_ctl.c $(CORE)/synth_ctl.c $(CORE)/synth_ctl.h
	cc -O2 -I$(CORE) ../rp2040/host_synth_ctl.c $(CORE)/synth_ctl.c -o $@

regs.txt: host_synth_ctl $(PACK)/ctl.bin song.sched
	./host_synth_ctl $(PACK)/ctl.bin song.sched $@

retrig_regs.txt: host_synth_ctl $(PACK)/ctl.bin retrigger.sched
	./host_synth_ctl $(PACK)/ctl.bin retrigger.sched $@

$(PACK)/samples.bin $(PACK)/ctl.bin:
	@echo "no GS2K pack in $(PACK): run make -C ../.. gs2k-pack (needs roms/mu2000)"; false

tables:
	cp $(GS2K)/tables/*.hex .

obj_top/Vtb: $(SRCS)
	verilator $(VFLAGS) -Mdir obj_top $(SRCS) -o Vtb > build.log 2>&1 || (grep -i "%error" build.log | head -20; false)

obj_top_base/Vtb: $(SRCS)
	verilator $(VFLAGS) -GPS_BASE=62 -Mdir obj_top_base $(SRCS) -o Vtb > build_base.log 2>&1 || (grep -i "%error" build_base.log | head -20; false)

define RETRIGGER
	./obj_top/Vtb +regs=retrig_regs.txt +nfr=7200 +retrig=0 | grep -vE "^- |Verilog .finish" | tail -12 | tee retrigger.log
	grep -q "GS2K-CARDTOP-PASS" retrigger.log
endef

run: obj_top/Vtb data retrig_regs.txt tables
	./obj_top/Vtb +expect=$(GS2K_HASH) | tail -8 | tee run.log
	grep -q "GS2K-CARDTOP-PASS" run.log
	$(RETRIGGER)

run-base: obj_top_base/Vtb data tables
	./obj_top_base/Vtb +expect=$(GS2K_HASH) | tail -9 | tee run_base.log
	grep -q "GS2K-CARDTOP-PASS" run_base.log

retrigger: obj_top/Vtb pack.mem retrig_regs.txt tables
	$(RETRIGGER)

record: obj_top/Vtb data tables
	./obj_top/Vtb | tail -9

# the hashed frames as gs2k.wav (48 kHz stereo), to listen to before recording a hash
listen: obj_top/Vtb data tables
	./obj_top/Vtb +raw=gs2k.raw | tail -3
	python3 -c "import wave,sys; d=open('gs2k.raw','rb').read(); w=wave.open('gs2k.wav','wb'); w.setnchannels(2); w.setsampwidth(2); w.setframerate(48000); w.writeframes(d); w.close()"
	rm -f gs2k.raw
	@echo "gs2k.wav"

clean:
	rm -rf obj_top obj_top_base build.log build_base.log run.log run_base.log *.hex pack.mem regs.txt retrig_regs.txt host_synth_ctl gs2k.raw gs2k.wav
