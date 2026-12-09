# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# build_gs2k.tcl — Rollin' Llama CARD bitstream, gs2k persona (rl_top_gs2k).
# XC7S50-2CSGA324, production pinout (board/rl_sc55_common.xdc).
# Run from a build dir; REPO = the rollin-llama checkout. Nothing external: the
# engine is in-repo (hdl/gs2k), its tables are formula-generated
# (tools/gs2k_mktables.py -> hdl/gs2k/tables, copied into the run dir here
# because Vivado resolves $readmemh relative to the run directory).
set REPO [file normalize [file dirname [info script]]/../..]
# the commit and tree state the build starts from, see build/common/source_stamp.tcl
source $REPO/build/common/source_stamp.tcl
set SRC_ENV {}
set SRC_STAMP [source_stamp $REPO $SRC_ENV]
set PART xc7s50csga324-2

# staging guard: a missing $readmemh file is only a CRITICAL WARNING, the ROM
# initialises to zero and the block RAMs are deleted
set_msg_config -id {Synth 8-4445} -new_severity ERROR
foreach t {coef exp2 sine ftab qtab meg_sine} { file copy -force $REPO/hdl/gs2k/tables/$t.hex ./$t.hex }

# engine + effects
foreach f {gs_blocks_f gs_pitch gs_exp2 gs_interp gs_fetch_p gs_engine_p gs_meg} { read_verilog -sv $REPO/hdl/gs2k/$f.sv }
read_verilog -sv $REPO/hdl/card/audio_hash.sv
read_verilog -sv $REPO/hdl/card/gs2k_core.sv

# card infrastructure
read_verilog -sv $REPO/hdl/card/rl_psram_ctrl.sv
read_verilog -sv $REPO/hdl/card/rl_psram_bridge.sv
read_verilog -sv $REPO/hdl/card/rl_afifo.sv
read_verilog -sv $REPO/hdl/card/rl_bulk_rx.sv
read_verilog -sv $REPO/hdl/card/rl_uart.sv
read_verilog -sv $REPO/hdl/card/rl_audio_stream.sv
read_verilog -sv $REPO/hdl/card/rl_i2s_tx.sv
read_verilog -sv $REPO/hdl/card/rl_dac_gain.sv
read_verilog -sv $REPO/hdl/card/rl_vol_rom.sv
read_verilog -sv $REPO/hdl/card/rl_clkgen.sv
read_verilog -sv $REPO/hdl/card/rl_top_gs2k.sv

read_xdc $REPO/board/rl_sc55_common.xdc

# -no_srlextract: without it the engine's wide pipeline stage registers (a
# 474-bit x 3 chain) infer as "static shift registers" on 14 RAMB18 in a
# configuration the bitstream DRC (AVAL-88) rejects; Vivado ignores per-signal
# srl_style attributes on the multi-identifier declarations.
# Only ~50 SRL16s exist elsewhere in the shell, cheap as flops.
synth_design -top rl_top_gs2k -part $PART \
    -verilog_define SYNTHESIS -no_srlextract \
    -directive AreaOptimized_high -resource_sharing on -control_set_opt_threshold 16
# post-synthesis block-RAM counts, reported only (no floor is asserted); the
# per-memory checks below cover the tables and the line cache
set nb [llength [get_cells -hier -filter {REF_NAME =~ RAMB36E1}]]
set nb18 [llength [get_cells -hier -filter {REF_NAME =~ RAMB18E1}]]
puts "GS2K_BRAM36 $nb GS2K_BRAM18 $nb18"
source $REPO/build/common/rom_check.tcl
assert_rom_bram coef 1
assert_rom_bram line_a 1     ;# the fetch unit's line cache (ftab is a LUT ROM: 1280 x 16 fits distributed RAM)

opt_design -directive ExploreArea
place_design -directive AltSpreadLogic_high
phys_opt_design
route_design -directive AlternateCLBRouting
phys_opt_design
report_utilization -file gs2k_util.rpt
report_utilization -hierarchical -file gs2k_hier.rpt
report_timing_summary -file gs2k_timing.rpt
report_drc -file gs2k_drc.rpt
puts "GS2K_WNS [get_property SLACK [get_timing_paths -setup -max_paths 1]]"
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
write_bitstream -force gs2k_card.bit
write_source_stamp $REPO $SRC_ENV $SRC_STAMP gs2k_card.bit gs2k_card.src
write_checkpoint -force gs2k_card.dcp
puts "== GS2K-CARD-BUILD-DONE =="
