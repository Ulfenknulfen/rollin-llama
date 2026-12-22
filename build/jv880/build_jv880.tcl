# SPDX-License-Identifier: GPL-2.0-or-later
# build_jv880.tcl: Rollin' Llama CARD bitstream, Roland JV-880 persona
# (rl_top_jv880). build/sc55mk1/build_sc55mk1.tcl with the JV-880 sources:
# hdl/jv880 (h8532_cpu_jv, a copy of the submodule's CPU with the jv strap)
# and the submodule's PCM engine.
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
# manifest must then be built with the instrumented fmt or persona_boot will wait
# forever for a format byte that never comes.
set TELEM 0
if {[lsearch $argv instr] >= 0} { set TELEM 1 }
# PSRAM latency study: `-tclargs instr missdelay=N` adds N clocks to every runtime
# memory miss (MEM_MISS_DELAY). Own run dir (<persona>-missdelay<N>-run); never a release.
set MISS_DELAY 0
foreach a $argv { if {[regexp {^missdelay=(\d+)$} $a -> n]} { set MISS_DELAY $n } }
puts "JV880_MEM_MISS_DELAY $MISS_DELAY"
puts "JV880_TELEM_INSTR $TELEM"

# --- staging guards ----------------------------------------------------------
# Vivado resolves $readmemh RELATIVE TO THE RUN DIRECTORY, and a missing data
# file (Synth 8-4445) is only a CRITICAL WARNING: the memory initialises to
# nothing, becomes constant zero, and its block RAMs are deleted. The result
# meets timing, boots and makes no sound, so the warning is an ERROR here.
set_msg_config -id {Synth 8-4445} -new_severity ERROR

# synth system (persona core): the H8/532 CPU + PCM engine from the sc55-hdl
# submodule, behind the in-repo wrapper shims.
read_verilog -sv $REPO/hdl/jv880/h8532_cpu_jv.sv
read_verilog -sv $REPO/hdl/jv880/h8532_core_jv.sv
read_verilog -sv $SC55_RTL/rtl/pcm_engine.sv
read_verilog -sv $REPO/hdl/pcm/pcm_core.sv
read_verilog -sv $REPO/hdl/jv880/synth_top_jv880.sv
read_verilog -sv $REPO/hdl/jv880/jv880_cpu_mem.sv
read_verilog -sv $REPO/hdl/fb01/fb_ram_dump.sv
read_verilog -sv $REPO/hdl/jv880/jv880_core.sv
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
read_verilog -sv $REPO/hdl/jv880/rl_top_jv880.sv

read_xdc $REPO/board/rl_sc55_common.xdc

synth_design -top rl_top_jv880 -part $PART \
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
puts "JV880_BRAM36 $nb"
# The floor is the mk1's 30 plus the NVRAM's 8 (four 8 KB banks).
set nb_floor 38
if {$nb < $nb_floor} { error "only $nb RAMB36E1 (expected $nb_floor post-synth) - a memory was optimised away" }

# The total above is necessary but NOT sufficient: it cannot catch a memory
# that occupied no block at all. Per-memory presence AND data checks:
source $REPO/build/common/rom_check.tcl
assert_bram_present rom1 8   ;# boot-pushed: empty in the bitstream
assert_bram_present u_mem/nv 8  ;# the NVRAM (four 8 KB banks): boot-pushed, the battery

opt_design -directive ExploreArea
# congestion flow: ram1/ram2 are flop arrays with replicated read muxes, a
# ~91% local hotspot under 63% global fill. The default and Explore placers
# route this into 16K overlaps; AltSpreadLogic targets this hotspot shape.
place_design -directive AltSpreadLogic_high
phys_opt_design
route_design -directive AlternateCLBRouting
phys_opt_design
report_utilization -file jv880_util.rpt
report_timing_summary -file jv880_timing.rpt
report_drc -file jv880_drc.rpt
puts "JV880_WNS [get_property SLACK [get_timing_paths -setup -max_paths 1]]"
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
write_bitstream -force jv880_card.bit
write_source_stamp $REPO $SRC_ENV $SRC_STAMP jv880_card.bit jv880_card.src
# post-implementation functional netlist + checkpoint (sim/funcsim verilates
# the netlist for gate-level golden runs; see sim/funcsim/Makefile)
write_checkpoint -force jv880_card.dcp
write_verilog -force -mode funcsim jv880_card_funcsim.v
puts "== JV880-CARD-BUILD-DONE =="
