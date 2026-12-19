# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# Gate-level sims: the netlist Vivado writes after implementation of each
# shipping build (build/<persona>/build_<persona>.tcl writes
# <persona>_card_funcsim.v beside the .bit), verilated with the cell models
# here and driven through the card's pins. The netlists use PS_RD_LAT=3 and
# 100 ms telemetry, with the PSRAM pair behind rl_sim_psram_pads.
#
# Cell models. The behavioral models tracked here are this project's own.
# The other cells the netlists use are Xilinx code and stay out of the repo:
# make cells copies them from a Vivado install and edits them for Verilator
# (stage_xilinx_cells.py; UNISIMS=<dir> or XILINX_VIVADO picks the install).
# The netlist itself carries module glbl.
#
# Fetch netlists:  make fetch-mt32 / fetch-cm32l / fetch-ship / fetch-ship-mk2
#                  (fetch-ship-all fetches all four)
# Stage data:      make data in sim/mt32top, sim/cm32ltop and sim/sc55mk1top;
#                  tools/rl_stage_roms.py and tools/rl_mk2_simmem.py for mk2
# Run:             mt32, cm32l (golden hash against the RTL tb), boot-sc55mk1
#                  (boot smoke), song-* (a MIDI file to a WAV, see below)
#
# CELLS is every .v here that is not a netlist, plus the Xilinx cells, so a
# missing Xilinx cell asks for make cells instead of failing in Verilator.
# NETLISTS matches the naming convention rather than a list of names, so any
# netlist copied here stays out of CELLS.
#
# SYNTH is the host:path of the build host's directory of Vivado runs, one
# subdirectory per persona (sc55mk1, sc55mk2, mt32, cm32l), run as in
# BUILDING.md. Example:
#   make fetch-mt32 SYNTH=buildhost:vivado-runs
SYNTH ?=
need-synth = $(if $(SYNTH),,$(error SYNTH is not set; run make $@ SYNTH=host:path))
.DEFAULT_GOAL := mt32

NETLISTS := $(wildcard *funcsim*.v)
XCELLS := BUFG.v BUFH.v IBUF.v INV.v IOBUF.v LDCE.v OBUF.v OBUFT.v \
          RAM256X1S.v RAMB18E1.v RAMB36E1.v SRL16E.v SRLC32E.v
CELLS := $(sort $(filter-out $(NETLISTS),$(wildcard *.v)) $(XCELLS))
UNISIMS ?=

cells:
	python3 stage_xilinx_cells.py $(UNISIMS)

$(XCELLS):
	@echo "$@ is not here. Stage the Xilinx cells first:"; \
	 echo "  make cells UNISIMS=<vivado>/data/verilog/src/unisims"; \
	 echo "  (or source Vivado's settings64.sh and run make cells)"; \
	 exit 1

SC55MK1_DATA := rom1.hex sdram_init.mem midi_chord.mem midi_bytes.txt
MT32_DATA := ctl_mt32.mem ctl_mt32_bytes.txt sdram_mt32_init.mem
CM32L_DATA := ctl_cm32l.mem ctl_cm32l_bytes.txt sdram_cm32l_init.mem
MK2_DATA := rom1_mk2.hex rom_sm.mem sdram_mk2.mem

MIDI_BYTES = $(shell cat midi_bytes.txt 2>/dev/null || echo 0)
CTL_MT32_BYTES = $(shell cat ctl_mt32_bytes.txt 2>/dev/null || echo 0)
# The mt32 firmware IS the control ROM, so the golden is per-image: carry the
# staged image's sha1 in and let the tb name it. sim/mt32top stages it.
CTL_MT32_ID    = $(shell cut -c1-16 ctl_mt32_src.txt 2>/dev/null || echo 0)
CTL_CM32L_BYTES = $(shell cat ctl_cm32l_bytes.txt 2>/dev/null || echo 0)
CTL_CM32L_ID    = $(shell cut -c1-16 ctl_cm32l_src.txt 2>/dev/null || echo 0)

.PHONY: cells mt32 cm32l boot-sc55mk1 fetch-ship \
        fetch-ship-mk2 fetch-mt32 fetch-cm32l fetch-ship-all data clean

# the real-ROM personas. build/mt32/build_mt32.tcl and build/cm32l/
# build_cm32l.tcl pass no generics, so these netlists are the SHIPPING config
# (100 ms telemetry), from the same run that writes the .bit.
fetch-mt32:
	$(need-synth)scp $(SYNTH)/mt32/mt32_card_funcsim.v .

fetch-cm32l:
	$(need-synth)scp $(SYNTH)/cm32l/cm32l_card_funcsim.v .

# all four shipping netlists, for the song targets below
fetch-ship-all: fetch-ship fetch-ship-mk2 fetch-mt32 fetch-cm32l

# shipping-config netlist (100 ms telemetry, DSPs in), emitted by
# build/sc55mk1/build_sc55mk1.tcl alongside the .bit
fetch-ship:
	$(need-synth)scp $(SYNTH)/sc55mk1/sc55mk1_card_funcsim.v .

# boot smoke: shipping netlist on the PSRAM pads model; see tb_boot_sc55mk1.sv
boot-sc55mk1: obj_boot_sc55mk1/Vtb $(SC55MK1_DATA)
	./obj_boot_sc55mk1/Vtb

obj_boot_sc55mk1/Vtb: sc55mk1_card_funcsim.v tb_boot_sc55mk1.sv ../psram/rl_sim_psram.sv ../psram/rl_sim_psram_pads.sv $(CELLS)
	verilator --binary -j 0 --timing --top-module tb_boot_sc55mk1 \
	    -GMIDI_BYTES=$(MIDI_BYTES) \
	    -Mdir obj_boot_sc55mk1 -Wno-fatal \
	    sc55mk1_card_funcsim.v tb_boot_sc55mk1.sv ../psram/rl_sim_psram.sv ../psram/rl_sim_psram_pads.sv $(CELLS) -o Vtb

# mt32 data is staged by sim/mt32top (which owns the ROM selection and the
# provenance stamp); ctl_mt32_src.txt rides along so CTL_MT32_ID cannot go
# stale against ctl_mt32.mem.
mt32: obj_mt32/Vtb $(MT32_DATA)
	./obj_mt32/Vtb 2>&1 | tee fs_mt32.log
	@grep -q "MT32-FUNCSIM-PASS" fs_mt32.log \
	  && echo "[funcsim mt32] GREEN" || { echo "[funcsim mt32] FAIL"; exit 1; }

obj_mt32/Vtb: mt32_card_funcsim.v tb_fs_mt32.sv ../psram/rl_sim_psram.sv ../psram/rl_sim_psram_pads.sv \
               ctl_mt32_src.txt $(CELLS)
	verilator --binary -j 0 --timing --top-module tb_fs_mt32 \
	    -GCTL_BYTES=$(CTL_MT32_BYTES) -GCTL_ID="64'h$(CTL_MT32_ID)" \
	    -Mdir obj_mt32 -Wno-fatal \
	    mt32_card_funcsim.v tb_fs_mt32.sv ../psram/rl_sim_psram.sv ../psram/rl_sim_psram_pads.sv $(CELLS) -o Vtb

# ---------------------------------------------------------------- cm32l
# A missing netlist says which script writes it, not "No rule to make target".
cm32l_card_funcsim.v:
	@echo "cm32l_card_funcsim.v is not here."; \
	 echo "  It is written by build/cm32l/build_cm32l.tcl, beside cm32l_card.bit."; \
	 echo "  Then:  make fetch-cm32l SYNTH=host:path && make cm32l"; \
	 echo "  (RTL peer: cd ../cm32ltop && make gate)"; \
	 exit 1

cm32l: obj_cm32l/Vtb $(CM32L_DATA)
	./obj_cm32l/Vtb 2>&1 | tee fs_cm32l.log
	@grep -q "CM32L-FUNCSIM-PASS" fs_cm32l.log \
	  && echo "[funcsim cm32l] GREEN" || { echo "[funcsim cm32l] FAIL"; exit 1; }

# cm32l data is staged by sim/cm32ltop (which owns the ROM selection and the
# provenance stamp); ctl_cm32l_src.txt rides along so CTL_CM32L_ID cannot go
# stale against ctl_cm32l.mem.
obj_cm32l/Vtb: cm32l_card_funcsim.v tb_fs_cm32l.sv ../psram/rl_sim_psram.sv ../psram/rl_sim_psram_pads.sv \
                ctl_cm32l_src.txt $(CELLS)
	verilator --binary -j 0 --timing --top-module tb_fs_cm32l \
	    -GCTL_BYTES=$(CTL_CM32L_BYTES) -GCTL_ID="64'h$(CTL_CM32L_ID)" \
	    -Mdir obj_cm32l -Wno-fatal \
	    cm32l_card_funcsim.v tb_fs_cm32l.sv ../psram/rl_sim_psram.sv ../psram/rl_sim_psram_pads.sv \
	    $(CELLS) -o Vtb

data: $(SC55MK1_DATA) $(MT32_DATA) ctl_mt32_src.txt \
      $(CM32L_DATA) ctl_cm32l_src.txt $(MK2_DATA)
rom1.hex sdram_init.mem midi_chord.mem midi_bytes.txt:
	ln -sf ../sc55mk1top/$@ $@
rom1_mk2.hex:
	ln -sf ../../build/data/sc55mk2/rom1.hex $@
rom_sm.mem:
	ln -sf ../../build/data/sc55mk2/rom_sm.mem $@
ctl_mt32.mem:
	ln -sf ../mt32top/ctl.mem $@
ctl_mt32_bytes.txt:
	ln -sf ../mt32top/ctl_bytes.txt $@
ctl_mt32_src.txt:
	ln -sf ../mt32top/ctl_src.txt $@
sdram_mt32_init.mem:
	ln -sf ../mt32top/sdram_init.mem $@
ctl_cm32l.mem:
	ln -sf ../cm32ltop/ctl.mem $@
ctl_cm32l_bytes.txt:
	ln -sf ../cm32ltop/ctl_bytes.txt $@
ctl_cm32l_src.txt:
	ln -sf ../cm32ltop/ctl_src.txt $@
sdram_cm32l_init.mem:
	ln -sf ../cm32ltop/sdram_init.mem $@

# ---- a MIDI file through the sc55mk2 card, WAV off the I2S pins -------------------
#   song-mk2      the SHIPPING build's gate-level netlist (~0.5 ms of sim per second:
#                 boot + 2 s of song is ~1.5 h); fetch-ship-mk2 first
#   song-mk2-rtl  the same testbench on the RTL (~13 ms/s: 20 s of song in ~30 min)
# make song-mk2 MID=/path/to/song.mid SECONDS=2 WAV=out/song_gate_2s.wav \
#      SONG_ARGS="+dout=1.16 +din=0.27 +tail_ms=200"
# Same MID + offset => the first SECONDS of both WAVs are comparable sample for sample.
# wavcmp_live.py compares a WAV that a run is still writing against a finished
# one and stops at the first differing frame:
#   python3 wavcmp_live.py out/song_rtl.wav out/song_gate.wav --kill obj_song_mk2/Vtb
MID ?=
SECONDS ?= 20
WAV ?= out/song.wav
SONG_ARGS ?=
PACK = out/pack_$(SECONDS)s.mem
SC55_RTL ?= ../../ext/sc55-hdl/rtl
HDL := ../../hdl
SONG_TB := tb_song_fs_sc55mk2.sv ../psram/rl_sim_psram.sv ../psram/rl_sim_psram_pads.sv ../wav/rl_wav_rec.sv
MK2_RTL := $(SC55_RTL)/h8532_cpu.sv $(HDL)/h8532/h8532_core.sv $(SC55_RTL)/pcm_engine.sv $(HDL)/pcm/pcm_core.sv \
        $(SC55_RTL)/sm37450_cpu.sv $(HDL)/sm37450/sm37450_core.sv $(HDL)/sc55/synth_top_mk2.sv \
        $(HDL)/card/sc55mk2_cpu_mem.sv $(HDL)/card/midi_replayer_smc.sv $(HDL)/card/audio_hash.sv \
        $(HDL)/card/sc55mk2_core.sv $(HDL)/card/rl_afifo.sv $(HDL)/card/rl_bulk_rx.sv $(HDL)/card/rl_uart.sv \
        $(HDL)/card/rl_audio_stream.sv $(HDL)/card/rl_disp_stream.sv $(HDL)/card/rl_aux_mux.sv $(HDL)/card/rl_i2s_tx.sv $(HDL)/card/rl_dac_gain.sv $(HDL)/card/rl_vol_rom.sv $(HDL)/card/rl_analog_stage.sv $(HDL)/card/rl_analog_coef.sv \
        $(HDL)/card/rl_psram_ctrl.sv $(HDL)/card/rl_psram_bridge.sv $(HDL)/card/rl_clkgen.sv \
        $(HDL)/card/rl_top_sc55mk2.sv ../models/rl_sim_prims.sv
.PHONY: song-mk2 song-mk2-rtl song-mk2-rtl-base
fetch-ship-mk2:
	$(need-synth)scp $(SYNTH)/sc55mk2/sc55mk2_card_funcsim.v .
$(PACK): $(MID)
	mkdir -p out
	python3 ../../tools/rl_mid2pack.py $(MID) out/pack_$(SECONDS)s.bin --mem $@ --offset-ms 300 --no-gs-reset \
	    --until-ms $$(( $(SECONDS) * 1000 )) --stats
sdram_mk2.mem:
	ln -sf ../sc55mk2/sdram_mk2.mem $@
SONG_DATA := rom1_mk2.hex rom_sm.mem sdram_mk2.mem
obj_song_mk2/Vtb: sc55mk2_card_funcsim.v $(SONG_TB) $(SONG_DATA) $(CELLS)
	verilator --binary -j 0 --timing --top-module tb_song_fs_sc55mk2 -GWAV_NAME='"$(WAV)"' \
	    -Mdir obj_song_mk2 -Wno-fatal sc55mk2_card_funcsim.v $(SONG_TB) $(CELLS) -o Vtb
obj_song_mk2_rtl/Vtb: $(MK2_RTL) $(SONG_TB) $(SONG_DATA)
	verilator --binary -j 0 --timing --top-module tb_song_fs_sc55mk2 -GWAV_NAME='"$(WAV)"' \
	    -I$(HDL)/pcm -Mdir obj_song_mk2_rtl -Wno-fatal $(MK2_RTL) $(SONG_TB) -o Vtb
song-mk2: obj_song_mk2/Vtb $(PACK)
	./obj_song_mk2/Vtb +midi=$(PACK) +midi_bytes=$$(wc -l < $(PACK) | tr -d ' ') $(SONG_ARGS)
song-mk2-rtl: obj_song_mk2_rtl/Vtb $(PACK)
	./obj_song_mk2_rtl/Vtb +midi=$(PACK) +midi_bytes=$$(wc -l < $(PACK) | tr -d ' ') $(SONG_ARGS)
# Resident-map gate (RTL): blank chips, the base register set to a nonzero
# base (+psbase=42, 0x2A units = 0x2A0000 halfwords), the whole ROM image pushed
# gapless and verified at the PHYSICAL address, then the song. The WAV must
# be sample-identical to the base-0 render (the core reads through the base).
song-mk2-rtl-base: obj_song_mk2_rtl/Vtb $(PACK)
	./obj_song_mk2_rtl/Vtb +midi=$(PACK) +midi_bytes=$$(wc -l < $(PACK) | tr -d ' ') +rompush +pushgap=0 +psbase=42 $(SONG_ARGS)

# own DSP48E1 model vs plain arithmetic, every configuration the netlists use
.PHONY: dsp-check
dsp-check:
	verilator --binary -j 0 --timing --top-module tb_dsp48e1 -Wno-fatal -Mdir obj_dsp tb_dsp48e1.sv DSP48E1.v -o Vtb >/dev/null
	./obj_dsp/Vtb

clean:
	rm -rf obj_* out *.log \
	       $(SC55MK1_DATA) $(MT32_DATA) $(MK2_DATA) \
	       ctl_mt32_src.txt $(CM32L_DATA) ctl_cm32l_src.txt \
	       rom1_mk1.hex sdram_mk1.mem

# ---- the same song bench for the other three personas ------------------------
# song-mk1 / song-mt32 / song-cm32l run the SHIPPING netlists (fetch-ship-all first),
# song-*-rtl the RTL.  One WAV per run, named by WAV= (compiled in).
#   make song-mt32 MID=/path/to/song.mid SECONDS=2 WAV=out/song_mt32_gate_2s.wav SONG_ARGS="+dout=1.16 +din=0.27 +tail_ms=200"
# Boot cost at gate level: mk1 firmware serves MIDI ~4.1 s after release, the
# LA control ROM signs on at ~1.4 s (the tbs wait on the telemetry ready bit).
CARD_COMMON := $(HDL)/card/rl_afifo.sv $(HDL)/card/rl_bulk_rx.sv $(HDL)/card/rl_uart.sv \
        $(HDL)/card/rl_audio_stream.sv $(HDL)/card/rl_disp_stream.sv $(HDL)/card/rl_aux_mux.sv $(HDL)/card/rl_i2s_tx.sv $(HDL)/card/rl_dac_gain.sv $(HDL)/card/rl_vol_rom.sv $(HDL)/card/rl_analog_stage.sv $(HDL)/card/rl_analog_coef.sv \
        $(HDL)/card/rl_psram_ctrl.sv $(HDL)/card/rl_psram_bridge.sv $(HDL)/card/rl_clkgen.sv ../models/rl_sim_prims.sv
MK1_RTL := $(SC55_RTL)/h8532_cpu.sv $(HDL)/h8532/h8532_core.sv $(SC55_RTL)/pcm_engine.sv $(HDL)/pcm/pcm_core.sv \
        $(HDL)/sc55/synth_top_mk1.sv $(HDL)/card/sc55mk1_cpu_mem.sv $(HDL)/card/midi_replayer.sv $(HDL)/card/audio_hash.sv \
        $(HDL)/card/sc55mk1_core.sv $(CARD_COMMON) $(HDL)/card/rl_top_sc55mk1.sv
MT32_RTL_DIR ?= ../../ext/mt32-hdl/rtl
MCS96 := $(HDL)/mcs96
LA_COMMON := $(MCS96)/mcs96_decode_pkg.sv $(MCS96)/mcs96_core.sv $(MCS96)/mcs96_sfr.sv $(MCS96)/mcs96_top.sv \
        $(MCS96)/mcs96_pacer.sv $(HDL)/mt32/mt32_xing.sv $(HDL)/mt32/mt32_fetch.sv $(MT32_RTL_DIR)/breverb_chip.sv \
        $(HDL)/card/midi_replayer.sv $(HDL)/card/audio_hash.sv $(CARD_COMMON) \
        $(MT32_RTL_DIR)/la32_chip.sv $(HDL)/mt32/mt32_outbuf.sv $(HDL)/mt32/mt32_la32.sv
MT32_RTL  := $(LA_COMMON) $(MCS96)/mt32_board.sv  $(HDL)/card/rl_top_mt32.sv
CM32L_RTL := $(LA_COMMON) $(MCS96)/cm32l_board.sv $(HDL)/card/rl_top_cm32l.sv
SONG_TB_MK1 := tb_song_fs_sc55mk1.sv ../psram/rl_sim_psram.sv ../psram/rl_sim_psram_pads.sv ../wav/rl_wav_rec.sv
SONG_TB_LA  := tb_song_fs_la.sv      ../psram/rl_sim_psram.sv ../psram/rl_sim_psram_pads.sv ../wav/rl_wav_rec.sv
MT32_G  := -DLA_TOP=rl_top_mt32  -GINIT_FILE='"sdram_mt32_init.mem"'  -GCTL_FILE='"ctl_mt32.mem"'  -GTAG='"MT32"'  -GFMT="8'h33"
CM32L_G := -DLA_TOP=rl_top_cm32l -GINIT_FILE='"sdram_cm32l_init.mem"' -GCTL_FILE='"ctl_cm32l.mem"' -GTAG='"CM32L"' -GFMT="8'h34"
sdram_mk1.mem:
	ln -sf ../sc55mk1top/sdram_init.mem $@
rom1_mk1.hex:
	ln -sf ../sc55mk1top/rom1.hex $@
SONG_DATA_MK1 := rom1_mk1.hex sdram_mk1.mem
SONG_DATA_MT32  := ctl_mt32.mem sdram_mt32_init.mem
SONG_DATA_CM32L := ctl_cm32l.mem sdram_cm32l_init.mem
.PHONY: song-mk1 song-mk1-rtl song-mt32 song-mt32-rtl song-cm32l song-cm32l-rtl
obj_song_mk1/Vtb: sc55mk1_card_funcsim.v $(SONG_TB_MK1) $(SONG_DATA_MK1) $(CELLS)
	verilator --binary -j 0 --timing --top-module tb_song_fs_sc55mk1 -GWAV_NAME='"$(WAV)"' \
	    -Mdir obj_song_mk1 -Wno-fatal sc55mk1_card_funcsim.v $(SONG_TB_MK1) $(CELLS) -o Vtb
# MK1_RTL_DEFS=-DWAVE_CEILING_PROBE: report the highest engine wave address
MK1_RTL_DEFS ?=
obj_song_mk1_rtl/Vtb: $(MK1_RTL) $(SONG_TB_MK1) $(SONG_DATA_MK1)
	verilator --binary -j 0 --timing --top-module tb_song_fs_sc55mk1 -GWAV_NAME='"$(WAV)"' $(MK1_RTL_DEFS) \
	    -I$(HDL)/pcm -Mdir obj_song_mk1_rtl -Wno-fatal $(MK1_RTL) $(SONG_TB_MK1) -o Vtb
obj_song_mt32/Vtb: mt32_card_funcsim.v $(SONG_TB_LA) $(SONG_DATA_MT32) $(CELLS)
	verilator --binary -j 0 --timing --top-module tb_song_fs_la -GWAV_NAME='"$(WAV)"' $(MT32_G) \
	    -Mdir obj_song_mt32 -Wno-fatal mt32_card_funcsim.v $(SONG_TB_LA) $(CELLS) -o Vtb
obj_song_mt32_rtl/Vtb: $(MT32_RTL) $(SONG_TB_LA) $(SONG_DATA_MT32)
	verilator --binary -j 0 --timing --top-module tb_song_fs_la -GWAV_NAME='"$(WAV)"' $(MT32_G) \
	    -Mdir obj_song_mt32_rtl -Wno-fatal $(MT32_RTL) $(SONG_TB_LA) -o Vtb
obj_song_cm32l/Vtb: cm32l_card_funcsim.v $(SONG_TB_LA) $(SONG_DATA_CM32L) $(CELLS)
	verilator --binary -j 0 --timing --top-module tb_song_fs_la -GWAV_NAME='"$(WAV)"' $(CM32L_G) \
	    -Mdir obj_song_cm32l -Wno-fatal cm32l_card_funcsim.v $(SONG_TB_LA) $(CELLS) -o Vtb
obj_song_cm32l_rtl/Vtb: $(CM32L_RTL) $(SONG_TB_LA) $(SONG_DATA_CM32L)
	verilator --binary -j 0 --timing --top-module tb_song_fs_la -GWAV_NAME='"$(WAV)"' $(CM32L_G) \
	    -Mdir obj_song_cm32l_rtl -Wno-fatal $(CM32L_RTL) $(SONG_TB_LA) -o Vtb
song-mk1: obj_song_mk1/Vtb $(PACK)
	./obj_song_mk1/Vtb +midi=$(PACK) +midi_bytes=$$(wc -l < $(PACK) | tr -d ' ') $(SONG_ARGS)
song-mk1-rtl: obj_song_mk1_rtl/Vtb $(PACK)
	./obj_song_mk1_rtl/Vtb +midi=$(PACK) +midi_bytes=$$(wc -l < $(PACK) | tr -d ' ') $(SONG_ARGS)
song-mt32: obj_song_mt32/Vtb $(PACK)
	./obj_song_mt32/Vtb +midi=$(PACK) +midi_bytes=$$(wc -l < $(PACK) | tr -d ' ') $(SONG_ARGS)
song-mt32-rtl: obj_song_mt32_rtl/Vtb $(PACK)
	./obj_song_mt32_rtl/Vtb +midi=$(PACK) +midi_bytes=$$(wc -l < $(PACK) | tr -d ' ') $(SONG_ARGS)
song-cm32l: obj_song_cm32l/Vtb $(PACK)
	./obj_song_cm32l/Vtb +midi=$(PACK) +midi_bytes=$$(wc -l < $(PACK) | tr -d ' ') $(SONG_ARGS)
song-cm32l-rtl: obj_song_cm32l_rtl/Vtb $(PACK)
	./obj_song_cm32l_rtl/Vtb +midi=$(PACK) +midi_bytes=$$(wc -l < $(PACK) | tr -d ' ') $(SONG_ARGS)

# differential probe for the cm32l gate/RTL delta: per-sample print of the pre-VCA
# mix and its parts (tb_song_fs_la.sv `PROBE_LA), stopped after +max_frames.
.PHONY: song-cm32l-probe song-cm32l-rtl-probe
obj_song_cm32l_probe/Vtb: cm32l_card_funcsim.v $(SONG_TB_LA) $(SONG_DATA_CM32L) $(CELLS)
	verilator --binary -j 0 --timing --top-module tb_song_fs_la -GWAV_NAME='"$(WAV)"' $(CM32L_G) -DPROBE_LA -DPROBE_CYC \
	    -DPROBE_GATE -Mdir obj_song_cm32l_probe -Wno-fatal cm32l_card_funcsim.v $(SONG_TB_LA) $(CELLS) -o Vtb
obj_song_cm32l_rtl_probe/Vtb: $(CM32L_RTL) $(SONG_TB_LA) $(SONG_DATA_CM32L)
	verilator --binary -j 0 --timing --top-module tb_song_fs_la -GWAV_NAME='"$(WAV)"' $(CM32L_G) -DPROBE_LA -DPROBE_CYC -DPROBE_SEGP \
	    -Mdir obj_song_cm32l_rtl_probe -Wno-fatal $(CM32L_RTL) $(SONG_TB_LA) -o Vtb
song-cm32l-probe: obj_song_cm32l_probe/Vtb $(PACK)
	./obj_song_cm32l_probe/Vtb +midi=$(PACK) +midi_bytes=$$(wc -l < $(PACK) | tr -d ' ') $(SONG_ARGS)
song-cm32l-rtl-probe: obj_song_cm32l_rtl_probe/Vtb $(PACK)
	./obj_song_cm32l_rtl_probe/Vtb +midi=$(PACK) +midi_bytes=$$(wc -l < $(PACK) | tr -d ' ') $(SONG_ARGS)
