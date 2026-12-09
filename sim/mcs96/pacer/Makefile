# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# mcs96_pacer unit test: the state-time pacer at both shipped configurations.
HDL := ../../../hdl/mcs96

POBJ  := obj_pacer
PBIN  := $(POBJ)/Vmcs96_pacer
# The same module at the card's clk_ctrl (49.152 MHz), 125/1536.  Both
# configurations are gates -- the personas run the CPU on clk_ctrl.
POBJ2 := obj_pacer1536
PBIN2 := $(POBJ2)/Vmcs96_pacer

PFLAGS := --cc --exe --build -j 4 -Mdir $(POBJ) --top-module mcs96_pacer \
    -Wall -Wno-fatal -CFLAGS "-std=c++17 -O2"

.PHONY: run pacer clean
run: pacer

pacer: $(PBIN) $(PBIN2)
	$(PBIN)  --add 125 --den 768  --mhz 24.576
	$(PBIN2) --add 125 --den 1536 --mhz 49.152

$(PBIN): $(HDL)/mcs96_pacer.sv tb_pacer.cpp
	verilator $(PFLAGS) $(HDL)/mcs96_pacer.sv tb_pacer.cpp

$(PBIN2): $(HDL)/mcs96_pacer.sv tb_pacer.cpp
	verilator $(PFLAGS) -Mdir $(POBJ2) \
	    -GADD_NUM=125 -GACC_DEN=1536 $(HDL)/mcs96_pacer.sv tb_pacer.cpp

clean:
	rm -rf $(POBJ) $(POBJ2)
