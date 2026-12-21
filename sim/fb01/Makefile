# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# The FB-01 persona (hdl/fb01) without the card around it.
#   make core    the whole machine with a test program of our own; with
#                ROM=<file> a real ROM: prints the LCD, writes out.s16
#   make refs    clone Nuked-OPM (LGPL-2.1) and superzazu/z80 (MIT), test
#                references only
#   make opm     single notes, algorithms, feedback, LFO, detune, rates and the
#                TL ramp: every sample must be identical, as YM2151 and YM2164
#   make z80     random programs in lockstep, interrupts included
#   make clean
NUKED ?= refs/Nuked-OPM
Z80REF ?= refs/z80
FB    := ../../hdl/fb01
EXACT := 0 1 2 3 10 11 12 13 20 21 30 31 32 33 34 35 36 37 40 41 42 43 44 45 46 47 \
         50 51 52 54 55 56 60 61 62 63 64 65 66 67 70 71 72 73 74 75 76 77 \
         102 108 114 118 122 123 124 125 126 127 128 129 130 131 207 211 215 219 223 224 226 229 231 \
         300 301 302 303 304 305 306 307
RAMP  := 310 311 312 313 314 315 316 317
.PHONY: core refs opm z80 clean
.DEFAULT_GOAL := core
refs:
	mkdir -p refs && git clone https://github.com/nukeykt/Nuked-OPM $(NUKED)
	git -C $(NUKED) checkout -q f209e6ed3712032b641d53ce8fb24824eae6adc3
	git clone https://github.com/superzazu/z80 $(Z80REF)
obj_opm%/VIKAOPM: opm_tb.cpp $(wildcard ../../hdl/fb01/ikaopm/*.v)
	gcc -O2 -c $(NUKED)/opm.c -o nuked$*.o
	verilator --cc --exe --build -j 0 -O3 -Wno-fatal -Wno-lint -GOPP=$* --top-module IKAOPM -Mdir obj_opm$* \
	  -CFLAGS "-O2 -DOPP_BUILD=$* -I$(abspath $(NUKED))" -LDFLAGS $(abspath nuked$*.o) ../../hdl/fb01/ikaopm/*.v opm_tb.cpp > build$*.log
opm: obj_opm0/VIKAOPM obj_opm1/VIKAOPM
	@for t in $(EXACT); do for o in 0 1; do T=$$t SEEDS=1 ./obj_opm$$o/VIKAOPM > run.log || { echo "FAIL scene $$t OPP=$$o"; cat run.log; exit 1; }; done; done
	@for t in $(RAMP); do T=$$t SEEDS=2 ./obj_opm1/VIKAOPM > run.log || { echo "FAIL ramp $$t"; cat run.log; exit 1; }; done
	@echo "OPM-ALL-PASS"
obj_z80/Vfb_cpu: z80_tb.cpp $(FB)/fb_cpu.sv $(wildcard $(FB)/tv80/*.v)
	gcc -O2 -c $(Z80REF)/z80.c -o z80ref.o
	verilator --cc --exe --build -j 0 -O3 -Wno-fatal -Wno-lint --top-module fb_cpu -Mdir obj_z80 \
	  -CFLAGS "-O2 -I$(abspath $(Z80REF))" -LDFLAGS $(abspath z80ref.o) $(FB)/tv80/*.v $(FB)/fb_cpu.sv z80_tb.cpp > buildz.log
z80: obj_z80/Vfb_cpu
	./obj_z80/Vfb_cpu 100000 1
	./obj_z80/Vfb_cpu 30000 24
obj_fb01/Vrl_fb01: fb01_tb.cpp $(wildcard $(FB)/*.sv $(FB)/tv80/*.v $(FB)/ikaopm/*.v)
	verilator --cc --exe --build -j 0 -O3 --public-flat-rw -Wno-fatal -Wno-lint --top-module rl_fb01 -Mdir obj_fb01 -CFLAGS -O2 \
	  $(FB)/ikaopm/*.v $(FB)/tv80/*.v $(FB)/fb_cpu.sv $(FB)/rl_fb01_src.sv $(FB)/rl_fb01.sv fb01_tb.cpp > buildf.log
core: obj_fb01/Vrl_fb01
	cp $(FB)/fb_fir.mem .
ifdef ROM
	./obj_fb01/Vrl_fb01 $(ROM) - out.s16 1
else
	python3 mktestrom.py testrom.bin
	./obj_fb01/Vrl_fb01 testrom.bin
endif
clean:
	rm -rf obj_opm0 obj_opm1 obj_z80 obj_fb01 *.o *.log fb_fir.mem testrom.bin out.s16
