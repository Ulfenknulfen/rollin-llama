# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# The BeepBlaster 2.0 (hdl/bb): its MCU against simavr, and the dual-MCU core
# against the audio model.
#
#   make core      bb_core on phrase.mid for 2 s of board time in each mode:
#                  its 48 kHz output must equal tools/bb_mkfir.py's model,
#                  computed from the MCUs' own step streams, bit for bit
#   make lockstep  bb_mcu against simavr one instruction at a time (see
#                  tb_mcu.cpp): phrase.mid in both modes and two dense random
#                  MIDI streams, 80 million instructions each. Needs a built
#                  simavr checkout in SIMAVR (make -C $SIMAVR/simavr libsimavr)
#                  and libelf.
#   make listen    the core's output for phrase.mid as bb_<mode>.wav (7.5 s)
#   make run       core and lockstep
#   make clean
HDL    := ../../hdl
SIMAVR ?= $(HOME)/simavr
SAV    := $(SIMAVR)/simavr
W      := -Wno-fatal -Wno-WIDTH -Wno-UNUSED -Wno-CASEOVERLAP -Wno-UNOPTFLAT
FW_HEX := $(HDL)/bb/firmware/BeepBlaster.hex

.PHONY: run core lockstep listen clean
SHELL := /bin/bash
.SHELLFLAGS := -o pipefail -c

run: core lockstep

bb_fw.mem: $(HDL)/bb/bb_fw.mem
	cp $< $@
bb_fw.hex: $(FW_HEX)
	cp $< $@

phrase.ev: phrase.mid mkevents.py
	python3 mkevents.py phrase.mid $@ 0.5
stress1.ev: mkstress.py
	python3 mkstress.py $@ 6 1
stress2.ev: mkstress.py
	python3 mkstress.py $@ 6 2

obj_core/tb_core: tb_core.cpp $(HDL)/bb/bb_core.sv $(HDL)/bb/bb_mcu.sv
	verilator --cc --exe --build -O3 -j 2 --public-flat-rw $W --top-module bb_core -Mdir obj_core \
	  $(HDL)/bb/bb_core.sv $(HDL)/bb/bb_mcu.sv tb_core.cpp \
	  -GFW_MEM='"bb_fw.mem"' -GFIR_MEM='"$(HDL)/bb/bb_fir.mem"' -o tb_core > build_core.log 2>&1 \
	  || (grep -i "%error" build_core.log | head -20; false)

obj_mcu/tb_mcu: tb_mcu.cpp tb_mcu.sv $(HDL)/bb/bb_mcu.sv
	@test -f $(SAV)/obj-*/libsimavr.a || { echo "no simavr in SIMAVR=$(SIMAVR): build it (make -C \$$SIMAVR/simavr libsimavr)"; false; }
	verilator --cc --exe --build -O3 -j 2 --public-flat-rw $W --top-module tb_mcu -Mdir obj_mcu \
	  tb_mcu.sv $(HDL)/bb/bb_mcu.sv tb_mcu.cpp \
	  -CFLAGS "-O2 -I$(abspath $(SAV))/sim -I$(abspath $(SAV))/sim/avr $(addprefix -I,$(wildcard $(abspath $(SAV))/obj-*))" \
	  -LDFLAGS "$(wildcard $(abspath $(SAV))/obj-*/libsimavr.a) -lelf" -o tb_mcu > build_mcu.log 2>&1 \
	  || (grep -i "%error" build_mcu.log | head -20; false)

core: obj_core/tb_core bb_fw.mem phrase.ev
	./obj_core/tb_core phrase.ev 2.0 1 && python3 check_core.py
	./obj_core/tb_core phrase.ev 2.0 0 && python3 check_core.py

lockstep: obj_mcu/tb_mcu bb_fw.mem bb_fw.hex phrase.ev stress1.ev stress2.ev
	./obj_mcu/tb_mcu phrase.ev 80000000 0x16 | tail -1 | tee lock.log; grep -q PASS lock.log
	./obj_mcu/tb_mcu phrase.ev 80000000 0x06 | tail -1 | tee lock.log; grep -q PASS lock.log
	./obj_mcu/tb_mcu stress1.ev 80000000 0x16 | tail -1 | tee lock.log; grep -q PASS lock.log
	./obj_mcu/tb_mcu stress2.ev 80000000 0x06 | tail -1 | tee lock.log; grep -q PASS lock.log

listen: obj_core/tb_core bb_fw.mem phrase.ev
	./obj_core/tb_core phrase.ev 7.5 1 && python3 check_core.py bb_bblaster.wav
	./obj_core/tb_core phrase.ev 7.5 0 && python3 check_core.py bb_bbtable.wav

clean:
	rm -rf obj_core obj_mcu build_core.log build_mcu.log lock.log bb_fw.mem bb_fw.hex *.ev out.raw steps1.bin steps2.bin bb_*.wav
