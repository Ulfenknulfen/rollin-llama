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
	rm -rf obj obj_core build.log build_core.log nv_out.bin

CORE_SRCS := $(SRCS) $(H)/jv880/jv880_cpu_mem.sv $(H)/fb01/fb_ram_dump.sv $(H)/card/midi_replayer.sv $(H)/card/audio_hash.sv $(H)/jv880/jv880_core.sv
.PHONY: core
core: obj_core/tb_core
obj_core/tb_core: $(CORE_SRCS) tb_jv880_core.cpp
	verilator --cc --exe --build -j 2 -O3 -Wno-fatal -Wno-lint -Wno-WIDTH -Wno-TIMESCALEMOD -I$(H)/pcm --top-module jv880_core \
	  -Mdir obj_core -CFLAGS "-O2 -std=c++17" $(CORE_SRCS) tb_jv880_core.cpp -o tb_core > build_core.log
