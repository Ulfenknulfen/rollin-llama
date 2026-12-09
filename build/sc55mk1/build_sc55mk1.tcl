# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# build_sc55mk1.tcl — Rollin' Llama CARD bitstream, SC-55 mk1 persona (rl_top_sc55mk1).
# XC7S50-2CSGA324, production pinout (board/rl_sc55_common.xdc).
# Run from an empty build dir; REPO = the rollin-llama checkout. rom1 is
# empty in the bitstream; the firmware pushes it at boot.
#
# The H8/532 CPU + PCM engine RTL comes from the sc55-hdl submodule
# (ext/sc55-hdl);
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

# Profiler build: `-tclargs instr` sets TELEM_INSTR=1, swapping the
# production fmt 0x51 telemetry for the fmt 0x53 layout that carries the wave
# miss/hit/wait counters, the tick counter and the wait-latency shape. The
# manifest must then be built with --sc55mk1-fmt 0x53 or persona_boot will wait
# forever for a format byte that never comes.
set TELEM 0
if {[lsearch $argv instr] >= 0} { set TELEM 1 }
# PSRAM latency study: `-tclargs instr missdelay=N` adds N clocks to every runtime
# memory miss (MEM_MISS_DELAY). Own run dir (<persona>-missdelay<N>-run); never a release.
set MISS_DELAY 0
foreach a $argv { if {[regexp {^missdelay=(\d+)$} $a -> n]} { set MISS_DELAY $n } }
puts "SC55MK1_MEM_MISS_DELAY $MISS_DELAY"
puts "SC55MK1_TELEM_INSTR $TELEM"

# --- staging guards ----------------------------------------------------------
# Vivado resolves $readmemh RELATIVE TO THE RUN DIRECTORY, and a missing data
# file (Synth 8-4445) is only a CRITICAL WARNING: the memory initialises to
# nothing, becomes constant zero, and its block RAMs are deleted. The result
# meets timing, boots and makes no sound, so the warning is an ERROR here.
set_msg_config -id {Synth 8-4445} -new_severity ERROR

# synth system (persona core): the H8/532 CPU + PCM engine from the sc55-hdl
# submodule, behind the in-repo wrapper shims.
read_verilog -sv $SC55_RTL/rtl/h8532_cpu.sv
read_verilog -sv $REPO/hdl/h8532/h8532_core.sv
read_verilog -sv $SC55_RTL/rtl/pcm_engine.sv
read_verilog -sv $REPO/hdl/pcm/pcm_core.sv
read_verilog -sv $REPO/hdl/sc55/synth_top_mk1.sv
read_verilog -sv $REPO/hdl/card/sc55mk1_cpu_mem.sv
read_verilog -sv $REPO/hdl/card/sc55mk1_core.sv
read_verilog -sv $REPO/hdl/card/midi_replayer.sv
read_verilog -sv $REPO/hdl/card/audio_hash.sv

# card infrastructure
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
read_verilog -sv $REPO/hdl/card/rl_top_sc55mk1.sv

read_xdc $REPO/board/rl_sc55_common.xdc

synth_design -top rl_top_sc55mk1 -part $PART \
    -include_dirs [list $REPO/hdl/pcm] \
    -verilog_define SYNTHESIS \
    -generic TELEM_INSTR=$TELEM -generic MEM_MISS_DELAY=$MISS_DELAY \
    -directive AreaOptimized_high -resource_sharing on -control_set_opt_threshold 16
# A pruned memory is invisible in timing and fatal to audio, so assert the
# count this design synthesises to.
# NOTE ON THIS NUMBER: it is a POST-SYNTHESIS count, checked here, and it is
# NOT the figure report_utilization prints after implementation — those differ
# legitimately, because RAMB18 pairs merge into tiles during place. mk2 reads
# 32+5 after synth and 33+4 after implementation, and asserting the latter here
# aborts a perfectly good build. Take replacement numbers from a
# synth-only run, never from a util report.
set nb [llength [get_cells -hier -filter {REF_NAME =~ RAMB36E1}]]
puts "SC55MK1_BRAM36 $nb"
# The floor is 30: the CPU presents rx_* pins and the wrapper's uart FIFO
# is 16 flops — no block-RAM uart FIFO exists in this design.
set nb_floor 30
if {$nb < $nb_floor} { error "only $nb RAMB36E1 (expected $nb_floor post-synth) - a memory was optimised away" }

# The total above is necessary but NOT sufficient: it cannot catch a memory
# that occupied no block at all. Per-memory presence AND data checks:
source $REPO/build/common/rom_check.tcl
assert_bram_present rom1 8   ;# boot-pushed: empty in the bitstream

opt_design -directive ExploreArea
# congestion flow: ram1/ram2 are flop arrays with replicated read muxes, a
# ~91% local hotspot under 63% global fill. The default and Explore placers
# route this into 16K overlaps; AltSpreadLogic targets this hotspot shape.
place_design -directive AltSpreadLogic_high
phys_opt_design
route_design -directive AlternateCLBRouting
phys_opt_design
report_utilization -file sc55mk1_util.rpt
report_timing_summary -file sc55mk1_timing.rpt
report_drc -file sc55mk1_drc.rpt
puts "SC55MK1_WNS [get_property SLACK [get_timing_paths -setup -max_paths 1]]"
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
write_bitstream -force sc55mk1_card.bit
write_source_stamp $REPO $SRC_ENV $SRC_STAMP sc55mk1_card.bit sc55mk1_card.src
# post-implementation functional netlist + checkpoint (sim/funcsim verilates
# the netlist for gate-level golden runs; see sim/funcsim/Makefile)
write_checkpoint -force sc55mk1_card.dcp
write_verilog -force -mode funcsim sc55mk1_card_funcsim.v
puts "== SC55MK1-CARD-BUILD-DONE =="
