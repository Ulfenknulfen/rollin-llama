# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# build_cm32l.tcl — Rollin' Llama CARD bitstream, REAL-ROM CM-32L persona.
# XC7S50-2CSGA324, production pinout (board/rl_mt32_sync.xdc: the one-MMCM
# timed 2:1 clock pair; the port list of rl_top_cm32l is identical to
# rl_top_mt32's, so the constraints file is shared verbatim).
#
# The la32_chip + breverb_chip RTL comes from the mt32-hdl submodule (ext/mt32-hdl);
# RL_MT32_RTL in the environment overrides the default path.
#
# ============================================================================
# THE BITSTREAM CONTAINS NO ROLAND DATA. This is a property of the design, not
# a policy statement, and it is worth being explicit about because it is the
# whole reason this persona exists.
#
#   * cm32l_gatearray's control ROM and SRAM are instantiated with an empty
#     ROM_HEX. Nothing is baked in. CM32L_CONTROL.ROM arrives over the bulk
#     link at boot, into the 0x700000 fill window, and lands in BRAM while the
#     CPU is held in reset (rl_top_cm32l's crom_* port).
#   * CM32L_PCM.ROM, both 512 KiB banks, lives in PSRAM, pushed the same way.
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

# MCS-96 complex: our CPU in its P8098 (BUS16 = 0) configuration, Roland's
# SECOND-GENERATION board, the recovered LA32 front end in its byte-window form
read_verilog -sv $REPO/hdl/mcs96/mcs96_decode_pkg.sv
read_verilog -sv $REPO/hdl/mcs96/mcs96_core.sv
read_verilog -sv $REPO/hdl/mcs96/mcs96_sfr.sv
read_verilog -sv $REPO/hdl/mcs96/mcs96_top.sv
read_verilog -sv $REPO/hdl/mcs96/mcs96_pacer.sv
read_verilog -sv $REPO/hdl/mcs96/cm32l_board.sv

# LA32 complex (shared verbatim with the mt32 persona): the chips from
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
read_verilog -sv $REPO/hdl/card/rl_top_cm32l.sv

read_xdc $REPO/board/rl_mt32_sync.xdc

# AreaOptimized_high, for the same MEASURED reason as build_mt32.tcl: that
# persona does not fit without it (35,834 -> 33,015 LUTs = 101.3% under the
# default directive; 28,619 = 87.8% under this one, same RTL, only the
# directive changed). This design is the same shape — the gen-2 board's beat
# FSM is a few dozen LUTs against mt32's even/odd pair, and the VCA is one
# 17x16 multiply — so it starts from the directive that is known to fit and
# the assertions below are what license it.
#
# Area directives can break array inference. On mt32 the block-RAM count
# under this directive is identical to the default run's, and every
# per-memory assertion passes. Those assertions are the licence. If one of them ever trips under an area
# directive, go back to the default and find the LUTs somewhere else -- do NOT
# relax the assertion.
#
# No -retiming: it migrates capture registers into mid-cloud DSPs. The
# mt32-hdl LA32 engine times single-cycle at 24.576 MHz with margin and needs
# no multicycle path. AreaOptimized_high does not enable retiming.
# Performance-profiler build: `-tclargs instr` sets TELEM_INSTR=1 (fmt 0x36,
# see rl_top_cm32l.sv); the image must then be built --cm32l-fmt 0x36. The
# generic is passed ONLY for that build so the production command line stays
# byte-identical.
set TELEM 0
if {[lsearch $argv instr] >= 0} { set TELEM 1 }
puts "CM32L_TELEM_INSTR $TELEM"
set GENERICS {}
if {$TELEM} { set GENERICS [list -generic TELEM_INSTR=1] }
# PSRAM latency study: `-tclargs instr missdelay=N` adds N clocks to every runtime
# memory miss (MEM_MISS_DELAY). Own run dir (<persona>-missdelay<N>-run); never a release.
# Like TELEM_INSTR, the generic is passed only when asked for.
set MISS_DELAY 0
foreach a $argv { if {[regexp {^missdelay=(\d+)$} $a -> n]} { set MISS_DELAY $n } }
puts "CM32L_MEM_MISS_DELAY $MISS_DELAY"
if {$MISS_DELAY > 0} { lappend GENERICS -generic MEM_MISS_DELAY=$MISS_DELAY }
synth_design -top rl_top_cm32l -part $PART {*}$GENERICS -directive AreaOptimized_high

# ============================================================================
# BLOCK-RAM FLOOR: 32 RAMB36 post-synth, the same as mt32. This persona's
# memories are the SAME SIZE as mt32's and differ only in SHAPE:
#     rom   65536 x 8  = 16 RAMB36   ONE flat byte-wide 64 KiB mask ROM
#                                    (mt32: rom_e + rom_o, 8 + 8)
#     sram  32768 x 8  =  8 RAMB36   ONE flat byte-wide 32 KiB SRAM
#                                    (mt32: sram_e + sram_o, 4 + 4)
# A whole memory going missing lands 8 to 16 tiles below the floor; a +-1
# packing difference must not abort a good build. Post-synth count only:
# RAMB18 pairs merge into tiles during place.
# ============================================================================
set nb [llength [get_cells -hier -filter {REF_NAME =~ RAMB36E1}]]
set n18 [llength [get_cells -hier -filter {REF_NAME =~ RAMB18E1}]]
puts "CM32L_BRAM36 $nb  CM32L_BRAM18 $n18"
if {$nb < 32} { error "only $nb RAMB36E1 (expected 32 post-synth); a memory was optimised away" }

# Per-memory checks. The total above is necessary but NOT sufficient: it cannot
# catch a memory that occupied no block at all. (rom_check.tcl is sourced
# above the synth.)
#
# Chip collapse tripwire (see build_mt32.tcl and rom_check.tcl): la32_chip's
# ALOG/LSIN are LUT ROMs, so a zeroed table shows up as a LUT collapse.
assert_lut_floor u_la32/u_chip 3000

# The user's, filled at run time — presence only, and the absence of INIT data
# is the point (see the header). If the ROM array ever inferred as LUTRAM this
# design would not fit at all, so this doubles as a fit tripwire.
#
# TWO NAMES, NOT FOUR, and that is the gen-2 board: ONE byte-wide 64 KiB ROM
# and ONE byte-wide 32 KiB SRAM, indexed by the BYTE address, where mt32_board
# has two byte-wide halves indexed by the WORD address. The block counts double
# accordingly (16 and 8 against 8+8 and 4+4). If these patterns ever match
# mt32_board's four arrays, something has been cross-wired
# between the two boards and this assertion is the place it shows up.
assert_bram_present u_board/u_ga/rom  16
assert_bram_present u_board/u_ga/sram  8

opt_design
place_design -directive Explore
phys_opt_design -directive AggressiveExplore
route_design -directive AggressiveExplore
phys_opt_design -directive AggressiveExplore
phys_opt_design -directive AggressiveExplore
report_utilization -file cm32l_util.rpt
report_utilization -hierarchical -file cm32l_util_hier.rpt
report_timing_summary -file cm32l_timing.rpt
report_drc -file cm32l_drc.rpt
puts "CM32L_WNS [get_property SLACK [get_timing_paths -setup -max_paths 1]]"
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
# CDC gate before the bitstream: see build/common/rom_check.tcl. As with mt32
# under the sync xdc, the clk_ctrl/clk_root pair is TIMED rather than
# declared asynchronous, so the CDC rules have little to say about it; the
# number is still recorded and must be driven down, never up.
#
# ONE EXTRA CROSSING TO WATCH HERE: the VCA duty handoff (vca_tog/vca_hold ->
# vca_gain). It is a toggle handshake with ASYNC_REG on the flag's two
# synchroniser stages and data that is stable for a whole PWM period around
# it, so report_cdc should classify it as safe (CDC-1/CDC-2 class). If it
# turns up as Critical, the handshake was flattened — do not raise the
# baseline, fix the structure.
assert_cdc 999

set BITBASE "cm32l_card"
write_bitstream -force ${BITBASE}.bit
write_source_stamp $REPO $SRC_ENV $SRC_STAMP ${BITBASE}.bit cm32l_card.src
# post-implementation functional netlist + checkpoint (sim/funcsim verilates
# the netlist for gate-level golden runs; see sim/funcsim/Makefile, target
# `cm32l`. A production run passes NO generics (TELEM_INSTR is only set by
# `-tclargs instr`, which is never a shipping build), so the netlist is the
# SHIPPING configuration, PS_RD_LAT=3 and 100 ms telemetry, and its tb pairs it
# with the PSRAM model behind pad delays, rl_sim_psram_pads)
write_checkpoint -force ${BITBASE}.dcp
write_verilog -force -mode funcsim ${BITBASE}_funcsim.v
puts "== CM32L-CARD-BUILD-DONE =="
