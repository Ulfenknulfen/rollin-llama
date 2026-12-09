# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# build_sc55mk2.tcl — Rollin' Llama CARD bitstream, SC-55mk2 persona
# (rl_top_sc55mk2). XC7S50-2CSGA324, production pinout (board/rl_sc55_common.xdc —
# same pins as the sc55mk1 persona). Run from an empty build dir. rom1 and
# the SM ROM (rom32) are empty in the bitstream; the firmware pushes them at boot.
#
# All three processor cores come from the sc55-hdl submodule (ext/sc55-hdl);
# RL_SC55_RTL in the environment overrides the default path.
set REPO [file normalize [file dirname [info script]]/../..]
# the commit and tree state the build starts from, see build/common/source_stamp.tcl
source $REPO/build/common/source_stamp.tcl
set SRC_ENV {RL_SC55_RTL}
set SRC_STAMP [source_stamp $REPO $SRC_ENV]
set SC55_RTL [file normalize $REPO/ext/sc55-hdl]
if {[info exists env(RL_SC55_RTL)]} { set SC55_RTL $env(RL_SC55_RTL) }
if {![file isdirectory $SC55_RTL/rtl]} { error "sc55-hdl not found at $SC55_RTL (run git submodule update --init, or set RL_SC55_RTL)" }
set PART xc7s50csga324-2

# --- staging guards ----------------------------------------------------------
# Vivado resolves $readmemh RELATIVE TO THE RUN DIRECTORY, and a missing data
# file (Synth 8-4445) is only a CRITICAL WARNING: the memory initialises to
# nothing, becomes constant zero, and its block RAMs are deleted. The result
# meets timing, boots and makes no sound, so the warning is an ERROR here.
set_msg_config -id {Synth 8-4445} -new_severity ERROR

# synth system (persona core: H8-MK2 + soft M37450 + mk2 PCM): the three
# processor cores from the sc55-hdl submodule, behind the in-repo wrapper
# shims. pcm_engine runs its MK1=0 personality here.
read_verilog -sv $SC55_RTL/rtl/h8532_cpu.sv
read_verilog -sv $REPO/hdl/h8532/h8532_core.sv
read_verilog -sv $SC55_RTL/rtl/pcm_engine.sv
read_verilog -sv $REPO/hdl/pcm/pcm_core.sv
read_verilog -sv $SC55_RTL/rtl/sm37450_cpu.sv
read_verilog -sv $REPO/hdl/sm37450/sm37450_core.sv
read_verilog -sv $REPO/hdl/sc55/synth_top_mk2.sv
read_verilog -sv $REPO/hdl/card/sc55mk2_cpu_mem.sv
read_verilog -sv $REPO/hdl/card/sc55mk2_core.sv
read_verilog -sv $REPO/hdl/card/midi_replayer_smc.sv
read_verilog -sv $REPO/hdl/card/audio_hash.sv

# card infrastructure (shared with the sc55mk1 persona)
read_verilog -sv $REPO/hdl/card/rl_psram_ctrl.sv
read_verilog -sv $REPO/hdl/card/rl_psram_bridge.sv
read_verilog -sv $REPO/hdl/card/rl_afifo.sv
read_verilog -sv $REPO/hdl/card/rl_bulk_rx.sv
read_verilog -sv $REPO/hdl/card/rl_uart.sv
read_verilog -sv $REPO/hdl/card/rl_audio_stream.sv
read_verilog -sv $REPO/hdl/card/rl_disp_stream.sv
read_verilog -sv $REPO/hdl/card/rl_aux_mux.sv
read_verilog -sv $REPO/hdl/card/rl_i2s_tx.sv
read_verilog -sv $REPO/hdl/card/rl_dac_gain.sv
read_verilog -sv $REPO/hdl/card/rl_vol_rom.sv
read_verilog -sv $REPO/hdl/card/rl_analog_stage.sv
read_verilog -sv $REPO/hdl/card/rl_analog_coef.sv
read_verilog -sv $REPO/hdl/card/rl_clkgen.sv
read_verilog -sv $REPO/hdl/card/rl_top_sc55mk2.sv

read_xdc $REPO/board/rl_sc55_common.xdc

# Performance-profiler build: `-tclargs instr` sets TELEM_INSTR=1 (fmt 0x54,
# see rl_top_sc55mk2.sv); the image must then be built --sc55mk2-fmt 0x54.
# The generic is passed ONLY for that build so the production command line
# stays byte-identical.
set TELEM 0
if {[lsearch $argv instr] >= 0} { set TELEM 1 }
puts "SC55MK2_TELEM_INSTR $TELEM"
set GENERICS {}
if {$TELEM} { set GENERICS [list -generic TELEM_INSTR=1] }
# PSRAM latency study: `-tclargs instr missdelay=N` adds N clocks to every runtime
# memory miss (MEM_MISS_DELAY). Own run dir (<persona>-missdelay<N>-run); never a release.
# Like TELEM_INSTR, the generic is passed only when asked for.
set MISS_DELAY 0
foreach a $argv { if {[regexp {^missdelay=(\d+)$} $a -> n]} { set MISS_DELAY $n } }
puts "SC55MK2_MEM_MISS_DELAY $MISS_DELAY"
if {$MISS_DELAY > 0} { lappend GENERICS -generic MEM_MISS_DELAY=$MISS_DELAY }

synth_design -top rl_top_sc55mk2 -part $PART \
    -include_dirs [list $REPO/hdl/pcm] \
    -verilog_define SYNTHESIS \
    {*}$GENERICS \
    -directive AreaOptimized_high -resource_sharing on -control_set_opt_threshold 16

# A pruned memory is invisible in timing and fatal to audio. The floor is 32;
# the word-wide wave cache is LUT/flop resident and uses no block RAM.
# NOTE ON THIS NUMBER: it is a POST-SYNTHESIS count, checked here, and it is
# NOT the figure report_utilization prints after implementation — those differ
# legitimately, because RAMB18 pairs merge into tiles during place. mk2 reads
# 32+5 after synth and 33+4 after implementation, and asserting the latter here
# aborts a perfectly good build. Take replacement numbers from a
# synth-only run, never from a util report.
set nb [llength [get_cells -hier -filter {REF_NAME =~ RAMB36E1}]]
puts "MK2_BRAM36 $nb"
if {$nb < 32} { error "only $nb RAMB36E1 (expected 32 post-synth) - a memory was optimised away" }

# The total above is necessary but NOT sufficient: it cannot catch a memory
# that occupied no block at all. Per-memory presence AND data checks:
source $REPO/build/common/rom_check.tcl
assert_bram_present rom1 8   ;# boot-pushed: empty in the bitstream
assert_bram_present rom32 1  ;# SM ROM, boot-pushed

# clk_aud (VCO/87) is functionally asynchronous to clk_sys: every crossing
# is a registered-gray + 2FF synchronizer (audio elastic FIFO) — timing
# them at the MMCM phase alignment is a false requirement that starves the
# real paths.
set_clock_groups -asynchronous \
    -group [get_clocks clk_aud_ub] \
    -group [get_clocks -filter {NAME !~ clk_aud_ub}]

opt_design -directive ExploreArea
# A second opt pass with remap recovers slices on top of ExploreArea: slice
# demand 7,038 -> 7,014 on this netlist. The mt32 recipe (plain opt_design,
# place -Explore, 3x AggressiveExplore phys_opt) gives 7,072 here, and
# -control_set_opt_threshold 32 takes synthesis to 40,938 LUTs.
opt_design -directive ExploreWithRemap
# sc55mk1's congestion flow: ram1/ram2 as flop arrays + replicated read muxes
# make a ~91% local hotspot under 63% global fill, and AltSpreadLogic targets
# that shape. mk2 is the larger design of the two.
place_design -directive AltSpreadLogic_high
phys_opt_design
route_design -directive AlternateCLBRouting
phys_opt_design
report_utilization -file sc55mk2_util.rpt
report_timing_summary -file sc55mk2_timing.rpt
report_drc -file sc55mk2_drc.rpt
puts "SC55MK2_WNS [get_property SLACK [get_timing_paths -setup -max_paths 1]]"
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
write_bitstream -force sc55mk2_card.bit
write_source_stamp $REPO $SRC_ENV $SRC_STAMP sc55mk2_card.bit sc55mk2_card.src
write_checkpoint -force sc55mk2_card.dcp
write_verilog -force -mode funcsim sc55mk2_card_funcsim.v
puts "== SC55MK2-CARD-BUILD-DONE =="
