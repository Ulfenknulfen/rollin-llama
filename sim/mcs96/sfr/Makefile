# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# MCS-96 directed unit gate for hdl/mcs96/mcs96_sfr.sv.
#
#   make build   verilate + compile both A/D variants
#   make run     run both
#   make all     build + run
#
# Two binaries, because AD_STATES is the one parameter whose value differs
# between the two MT-32 generations and both have to be pinned:
#   ad168  C8095-90, the OLD MT-32 board   (DS p.6-54)
#   ad88   P8098 / 8X9XBH, the NEW board   (AO p.1-36)

ROOT := $(abspath ../../..)
HDL  := $(ROOT)/hdl/mcs96

VFLAGS := --cc --exe --build -j 4 --top-module mcs96_sfr -Wall -Wno-fatal

.PHONY: all build run clean

all: run

build: obj_168/Vmcs96_sfr obj_88/Vmcs96_sfr

obj_168/Vmcs96_sfr: $(HDL)/mcs96_sfr.sv tb_sfr.cpp
	verilator $(VFLAGS) -Mdir obj_168 -GAD_STATES=168 \
	    -CFLAGS "-std=c++17 -O2 -DTB_AD_STATES=168" \
	    $(HDL)/mcs96_sfr.sv tb_sfr.cpp

obj_88/Vmcs96_sfr: $(HDL)/mcs96_sfr.sv tb_sfr.cpp
	verilator $(VFLAGS) -Mdir obj_88 -GAD_STATES=88 \
	    -CFLAGS "-std=c++17 -O2 -DTB_AD_STATES=88" \
	    $(HDL)/mcs96_sfr.sv tb_sfr.cpp

run: build
	./obj_168/Vmcs96_sfr
	./obj_88/Vmcs96_sfr
	@echo "=== SFR UNIT GATE: GREEN (both A/D variants) ==="

clean:
	rm -rf obj_168 obj_88
