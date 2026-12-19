# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# build_mt32.tcl — Rollin' Llama CARD bitstream, REAL-ROM MT-32 persona.
# XC7S50-2CSGA324, production pinout (board/rl_mt32_sync.xdc: the one-MMCM
# timed 2:1 clock pair; rl_top_cm32l has the same port list, so the cm32l
# persona uses the same constraints file).
#
# The la32_chip + breverb_chip RTL comes from the mt32-hdl submodule (ext/mt32-hdl);
# RL_MT32_RTL in the environment overrides the default path.
#
# ============================================================================
# THE BITSTREAM CONTAINS NO ROLAND DATA. This is a property of the design, not
# a policy statement, and it is worth being explicit about because it is the
# whole reason this persona exists.
#
#   * mt32_gatearray's control ROM and SRAM are instantiated with empty
#     ROM_E_HEX/ROM_O_HEX. Nothing is baked in. MT32_CONTROL.ROM arrives over
#     the bulk link at boot, into the 0x700000 fill window, and lands in BRAM
#     while the CPU is held in reset (rl_top_mt32's crom_* port).
#   * MT32_PCM.ROM lives in PSRAM, pushed the same way.
#   * There is therefore NOTHING to stage in the run dir at all: no firmware
#     hex (the firmware IS the user's control ROM and it is never in the
#     image), and no table files either — la32_chip carries its ALOG/LSIN
#     tables as localparam LUT ROMs.
# ============================================================================
set REPO [file normalize [file dirname [info script]]/../..]
# the commit and tree state the build starts from, see build/common/source_stamp.tcl
source $REPO/build/common/source_stamp.tcl
set SRC_ENV {RL_MT32_RTL}
set SRC_STAMP [source_stamp $REPO $SRC_ENV]
set MT32_RTL [file normalize $REPO/ext/mt32-hdl]
if {[info exists env(RL_MT32_RTL)]} { set MT32_RTL $env(RL_MT32_RTL) }
if {![file isdirectory $MT32_RTL/rtl]} { error "mt32-hdl not found at $MT32_RTL (run git submodule update --init, or set RL_MT32_RTL)" }
set PART xc7s50csga324-2

# --- staging guards ----------------------------------------------------------
# NONE, and why that is not a relaxation: this design's $readmemh set is
# genuinely empty. The control ROM arrives at run time (checked for PRESENCE
# below, assert_bram_present — the failure mode that replaces the missing-file
# one here), and the LA32 tables are localparams inside la32_chip
# (guarded by the collapse floor below).
source $REPO/build/common/rom_check.tcl
set_msg_config -id {Synth 8-4445} -new_severity ERROR

# MCS-96 complex: our CPU, Roland's board, the recovered LA32 front end
read_verilog -sv $REPO/hdl/mcs96/mcs96_decode_pkg.sv
read_verilog -sv $REPO/hdl/mcs96/mcs96_core.sv
read_verilog -sv $REPO/hdl/mcs96/mcs96_sfr.sv
read_verilog -sv $REPO/hdl/mcs96/mcs96_top.sv
read_verilog -sv $REPO/hdl/mcs96/mcs96_pacer.sv
read_verilog -sv $REPO/hdl/mcs96/mt32_board.sv

# LA32 complex (shared verbatim with the cm32l persona): the chips from
# the mt32-hdl submodule, plus the in-repo wrapper and infrastructure.
read_verilog -sv $REPO/hdl/mt32/mt32_xing.sv
read_verilog -sv $REPO/hdl/mt32/mt32_fetch.sv
read_verilog -sv $MT32_RTL/rtl/breverb_chip.sv
read_verilog -sv $MT32_RTL/rtl/la32_chip.sv
read_verilog -sv $REPO/hdl/mt32/mt32_outbuf.sv
read_verilog -sv $REPO/hdl/mt32/mt32_la32.sv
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
read_verilog -sv $REPO/hdl/card/rl_top_mt32.sv

read_xdc $REPO/board/rl_mt32_sync.xdc

# AreaOptimized_high, and the reason is that this persona does not fit without
# it. MEASURED, same RTL, only the directive changed:
#
#                       post-synth LUTs   after opt_design   of 32600
#   (default)                 35834            33015          101.3%  NO FIT
#   -directive AreaOptimized_high             35705            28619   87.8%
#
# Note WHERE the difference lands: synthesis produces almost the same LUT count
# either way: it is opt_design that can compress the area-directed netlist and
# cannot compress the default one.
#
# Area directives can break array inference. Under this directive the
# block-RAM count is 32, identical to the default run's, and every per-memory
# assertion below passes. Those assertions are the licence to use it. If one of them ever trips under an
# area directive, go back to the default and find the LUTs somewhere else --
# do NOT relax the assertion.
#
# No -retiming: it migrates capture registers into mid-cloud DSPs. The
# mt32-hdl LA32 engine times single-cycle at 24.576 MHz with margin and needs
# no multicycle path. AreaOptimized_high does not enable retiming.
# Performance-profiler build: `-tclargs instr` sets TELEM_INSTR=1 (fmt 0x35,
# see rl_top_mt32.sv); the image must then be built --mt32-fmt 0x35. The
# generic is passed ONLY for that build so the production command line stays
# byte-identical.
set TELEM 0
if {[lsearch $argv instr] >= 0} { set TELEM 1 }
puts "MT32_TELEM_INSTR $TELEM"
set GENERICS {}
if {$TELEM} { set GENERICS [list -generic TELEM_INSTR=1] }
# PSRAM latency study: `-tclargs instr missdelay=N` adds N clocks to every runtime
# memory miss (MEM_MISS_DELAY). Own run dir (<persona>-missdelay<N>-run); never a release.
# Like TELEM_INSTR, the generic is passed only when asked for.
set MISS_DELAY 0
foreach a $argv { if {[regexp {^missdelay=(\d+)$} $a -> n]} { set MISS_DELAY $n } }
puts "MT32_MEM_MISS_DELAY $MISS_DELAY"
if {$MISS_DELAY > 0} { lappend GENERICS -generic MEM_MISS_DELAY=$MISS_DELAY }
synth_design -top rl_top_mt32 -part $PART {*}$GENERICS -directive AreaOptimized_high

# ============================================================================
# BLOCK-RAM FLOOR: 32 RAMB36, the measured post-synth count under
# -directive AreaOptimized_high (plus 3 RAMB18). The gate array alone holds 24
# (hdl/mcs96/mt32_board.sv; a 32768-deep byte array cascades 8 RAMB36):
#     rom_e, rom_o    2 x 32768 x 8 = 16 RAMB36   64 KiB control ROM
#     sram_e, sram_o  2 x 16384 x 8 =  8 RAMB36   32 KiB SRAM
# Any WHOLE memory going missing lands 4 to 16 tiles below the floor. Do not
# raise it to leave no slack: a RAMB36/RAMB18 packing shift of one is normal.
# Post-synth count only: RAMB18 pairs merge into tiles during place, and an
# implementation number asserted here aborts a good build.
# ============================================================================
set nb [llength [get_cells -hier -filter {REF_NAME =~ RAMB36E1}]]
set n18 [llength [get_cells -hier -filter {REF_NAME =~ RAMB18E1}]]
puts "MT32_BRAM36 $nb  MT32_BRAM18 $n18"
if {$nb < 32} { error "only $nb RAMB36E1 (expected 32 post-synth); a memory was optimised away" }

# Per-memory checks. The total above is necessary but NOT sufficient: it cannot
# catch a memory that occupied no block at all. (rom_check.tcl is sourced
# above the synth.)
#
# Chip collapse tripwire: ALOG/LSIN are localparam LUT ROMs inside la32_chip,
# not block RAM, so no cell carries their names. A zeroed table folds the
# datapath to a constant and the LUT count collapses (see rom_check.tcl).
assert_lut_floor u_la32/u_chip 3000
# The user's, filled at run time — presence only, and the absence of INIT data
# is the point (see the header). If the ROM array ever inferred as LUTRAM this
# design would not fit at all, so this doubles as a fit tripwire.
assert_bram_present u_board/u_ga/rom_e  8
assert_bram_present u_board/u_ga/rom_o  8
assert_bram_present u_board/u_ga/sram_e 4
assert_bram_present u_board/u_ga/sram_o 4

opt_design
place_design -directive Explore
phys_opt_design -directive AggressiveExplore
route_design -directive AggressiveExplore
phys_opt_design -directive AggressiveExplore
phys_opt_design -directive AggressiveExplore
report_utilization -file mt32_util.rpt
report_utilization -hierarchical -file mt32_util_hier.rpt
report_timing_summary -file mt32_timing.rpt
report_drc -file mt32_drc.rpt
puts "MT32_WNS [get_property SLACK [get_timing_paths -setup -max_paths 1]]"
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
# CDC gate before the bitstream: see build/common/rom_check.tcl. Under the
# sync xdc the clk_ctrl/clk_root pair is TIMED rather than declared
# asynchronous, so the CDC rules have little to say about it; the number is
# still recorded and must be driven down, never up.
assert_cdc 999

set BITBASE "mt32_card"
write_bitstream -force ${BITBASE}.bit
write_source_stamp $REPO $SRC_ENV $SRC_STAMP ${BITBASE}.bit mt32_card.src
# post-implementation functional netlist + checkpoint (sim/funcsim verilates
# the netlist for gate-level golden runs; see sim/funcsim/Makefile)
write_checkpoint -force ${BITBASE}.dcp
write_verilog -force -mode funcsim ${BITBASE}_funcsim.v
puts "== MT32-CARD-BUILD-DONE =="
