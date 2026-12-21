# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# bb card-top gate: rl_top_bb at the pins (clkgen sim primitives, rl_bulk_rx,
# the PSRAM bridge and controller, bb_core with its two MCUs, the OPL3
# (rl_opl3), the 48 kHz audio path, rl_uart), booted in each mode and played
# a short MIDI phrase over the service UART (OPL3: register writes over the
# bulk link). See tb_rl_top_bb.sv for the checks.
#
#   make run     all modes (BB_BTS, BB_Beep, OPL3, then FB01)
#   make record  the same without the hash check, printing the hashes
#   make clean
#
# BB_HASH_* are regression baselines of the current RTL, not references from
# the original board: sim/bb (make -C ../bb test) checks the MCU against
# simavr and the audio path against its model. BB_HASH_2 is the OPL3 mode's:
# its chip (gtaylormb/opl3_fpga) was checked against Nuked-OPL3 on the same
# register writes when it went in (same spectrum, scaled by 48 / 49.716 kHz).
HDL  := ../../hdl
CARD := $(HDL)/card

BB_HASH_1 := 3b60b9baf835697f
BB_HASH_0 := 5d79dc2eed3652c1
BB_HASH_2 := bbe48114008859d9
OPL3 := $(HDL)/opl3/vendor
BB_HASH_4 := 7f3913eff2370259
FB   := $(HDL)/fb01

SRCS := $(OPL3)/opl3_pkg.sv $(filter-out $(OPL3)/opl3_pkg.sv,$(wildcard $(OPL3)/*.sv)) $(HDL)/opl3/rl_opl3_lpf.sv $(HDL)/opl3/rl_opl3.sv \
        $(HDL)/bb/bb_mcu.sv $(HDL)/bb/bb_core.sv \
        $(wildcard $(FB)/tv80/*.v) $(wildcard $(FB)/ikaopm/*.v) $(FB)/fb_cpu.sv $(FB)/rl_fb01_src.sv $(FB)/rl_fb01.sv $(FB)/fb_ram_dump.sv \
        $(CARD)/rl_disp_stream.sv $(CARD)/rl_aux_mux.sv \
        $(CARD)/rl_afifo.sv $(CARD)/rl_bulk_rx.sv $(CARD)/rl_uart.sv $(CARD)/rl_audio_stream.sv \
        $(CARD)/rl_i2s_tx.sv $(CARD)/rl_dac_gain.sv $(CARD)/rl_vol_rom.sv $(CARD)/rl_psram_ctrl.sv $(CARD)/rl_psram_bridge.sv \
        $(CARD)/rl_clkgen.sv $(CARD)/rl_top_bb.sv \
        ../models/rl_sim_prims.sv ../psram/rl_sim_psram.sv ../psram/rl_sim_psram_pads.sv \
        tb_rl_top_bb.sv
VFLAGS := --binary -j 0 --timing --top-module tb_rl_top_bb -Wno-fatal -Wno-WIDTH -Wno-UNUSED -Wno-CASEOVERLAP -Wno-UNOPTFLAT -Wno-lint -Wno-TIMESCALEMOD

.PHONY: run record clean
SHELL := /bin/bash
.SHELLFLAGS := -o pipefail -c

bb_fw.mem: $(HDL)/bb/bb_fw.mem
	cp $< $@
bb_fir.mem: $(HDL)/bb/bb_fir.mem
	cp $< $@
fb_fir.mem: $(FB)/fb_fir.mem
	cp $< $@
testrom.mem: ../fb01/mktestrom.py
	python3 $< $@ fast

obj_top/Vtb: $(SRCS)
	verilator $(VFLAGS) -Mdir obj_top $(SRCS) -o Vtb > build.log 2>&1 || (grep -i "%error" build.log | head -20; false)

run: obj_top/Vtb bb_fw.mem bb_fir.mem fb_fir.mem testrom.mem
	./obj_top/Vtb +mode=1 $(if $(BB_HASH_1),+expect=$(BB_HASH_1)) | grep -vE "^- |Verilog .finish" | tail -8 | tee run1.log
	grep -q "BB-CARDTOP-PASS" run1.log
	./obj_top/Vtb +mode=0 $(if $(BB_HASH_0),+expect=$(BB_HASH_0)) | grep -vE "^- |Verilog .finish" | tail -8 | tee run0.log
	grep -q "BB-CARDTOP-PASS" run0.log
	./obj_top/Vtb +mode=2 $(if $(BB_HASH_2),+expect=$(BB_HASH_2)) | grep -vE "^- |Verilog .finish" | tail -8 | tee run2.log
	grep -q "BB-CARDTOP-PASS" run2.log
	./obj_top/Vtb +mode=4 $(if $(BB_HASH_4),+expect=$(BB_HASH_4)) | grep -vE "^- |Verilog .finish" | tail -9 | tee run4.log
	grep -q "BB-CARDTOP-PASS" run4.log

record: obj_top/Vtb bb_fw.mem bb_fir.mem fb_fir.mem testrom.mem
	./obj_top/Vtb +mode=1 | grep BB_HASH
	./obj_top/Vtb +mode=0 | grep BB_HASH
	./obj_top/Vtb +mode=2 | grep BB_HASH
	./obj_top/Vtb +mode=4 | grep BB_HASH

clean:
	rm -rf obj_top build.log run0.log run1.log run2.log run4.log bb_fw.mem bb_fir.mem fb_fir.mem testrom.mem
