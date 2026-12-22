# SPDX-License-Identifier: GPL-2.0-or-later
# JV-880 synth (hdl/jv880: h8532_cpu_jv + the mk2 PCM) against a C++ model of
# its memories (tb_jv880.cpp). The reference is Nuked-SC55 (nukeykt, master)
# with the interpolation table as ext/sc55-hdl implements it (before Nuked's
# commit 9c98ab9), run headless; see README.md.
#   make tb                       build obj/tb
#   ./obj/tb <romdir> <frames> <out.raw> [nvram|-] [midi log|-] [nvram out|-] [keys]
H := ../../hdl
R ?= ../../ext/sc55-hdl/rtl
SRCS := $(H)/jv880/h8532_cpu_jv.sv $(H)/jv880/h8532_core_jv.sv $(R)/pcm_engine.sv $(H)/pcm/pcm_core.sv $(H)/jv880/synth_top_jv880.sv
.PHONY: tb clean
tb: obj/tb
obj/tb: $(SRCS) tb_jv880.cpp
	verilator --cc --exe --build -j 2 -O3 -Wno-fatal -Wno-lint -Wno-WIDTH -I$(H)/pcm --top-module synth_top_jv880 \
	  -Mdir obj -CFLAGS "-O2 -std=c++17" $(SRCS) tb_jv880.cpp -o tb > build.log
clean:
	rm -rf obj build.log
