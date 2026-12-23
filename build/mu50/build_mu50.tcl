# SPDX-License-Identifier: GPL-2.0-or-later
# build_mu50.tcl: Rollin' Llama CARD bitstream, Yamaha MU50 persona
# (rl_top_mu50). The build/jv880 recipe with the MU50 sources: hdl/mu50 (the
# H8/3003 generated from MAME's h8.lst, its peripherals, the SWP00 with the
# MEG microcode meg_ucode.hex) and the card shell.
# XC7S50-2CSGA324, production pinout (board/rl_sc55_common.xdc).
# Run from an empty build dir; REPO = the rollin-llama checkout. The program
# ROM, the waves and the battery RAM are pushed by the firmware at boot.
set REPO [file normalize [file dirname [info script]]/../..]
source $REPO/build/common/source_stamp.tcl
set SRC_ENV {}
set SRC_STAMP [source_stamp $REPO $SRC_ENV]
set PART xc7s50csga324-2

# a missing $readmemh file (the MEG microcode) is an error, not a warning
set_msg_config -id {Synth 8-4445} -new_severity ERROR
# Vivado resolves $readmemh relative to the run directory: stage the microcode here
file copy -force $REPO/hdl/mu50/meg_ucode.hex meg_ucode.hex
foreach f {uh8_ucode.hex uh8_dec1.hex uh8_dec2.hex} { file copy -force $REPO/hdl/mu50/$f $f }

# the MU50 (uh8_core: the compact H8/300H, micro-code from mkh8u.py)
read_verilog -sv $REPO/hdl/mu50/uh8_core.sv
read_verilog -sv $REPO/hdl/mu50/h83003_io.sv
read_verilog -sv $REPO/hdl/mu50/mu50_board.sv
read_verilog -sv $REPO/hdl/mu50/swp00_awm.sv
read_verilog -sv $REPO/hdl/mu50/swp00_wcache.sv
read_verilog -sv $REPO/hdl/mu50/swp00_meg.sv
read_verilog -sv $REPO/hdl/mu50/swp00.sv
read_verilog -sv $REPO/hdl/mu50/mu50_ram.sv
read_verilog -sv $REPO/hdl/mu50/mu50_core.sv
read_verilog -sv $REPO/hdl/fb01/fb_ram_dump.sv
read_verilog -sv $REPO/hdl/mu50/mu50_card.sv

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
read_verilog -sv $REPO/hdl/mu50/rl_top_mu50.sv

read_xdc $REPO/board/rl_sc55_common.xdc

synth_design -top rl_top_mu50 -part $PART \
    -include_dirs [list $REPO/hdl/mu50] \
    -verilog_define SYNTHESIS \
    -directive AreaOptimized_high -resource_sharing on -control_set_opt_threshold 16
# post-synthesis block RAM count (see build_jv880.tcl for why post-synthesis)
report_utilization -hierarchical -hierarchical_depth 4 -file mu50_util_hier.rpt
set nb [llength [get_cells -hier -filter {REF_NAME =~ RAMB36E1}]]
set nb18 [llength [get_cells -hier -filter {REF_NAME =~ RAMB18E1}]]
puts "MU50_BRAM36 $nb  MU50_BRAM18 $nb18"
# floor: the 64 KB RAM (16), the H8 micro-code (4), caches (8)
set nb_floor 24
if {$nb < $nb_floor} { error "only $nb RAMB36E1 (expected >= $nb_floor post-synth) - a memory was optimised away" }
source $REPO/build/common/rom_check.tcl
assert_bram_present u_meg/ 7          ;# MEG: offs + cst + cache
assert_lut_floor u_core/u_core/u_swp/u_meg 2000 ;# its microcode lands in LUTs: a ROM without contents would collapse
assert_rom_bram u_cpu/ 10            ;# H8 micro-code + decode tables (u_reg, d1_q, d2_q: contents from uh8_*.hex)
assert_bram_present u_ram_ 16           ;# the 64 KB RAM: boot-pushed, the battery
assert_bram_present rc_dat 2            ;# the program ROM cache

# clk_aud (VCO/80) is functionally asynchronous to clk_sys: every crossing
# is a registered-gray + 2FF synchronizer, as in the sc55mk2 build.
set_clock_groups -asynchronous \
    -group [get_clocks clk_aud_ub] \
    -group [get_clocks -filter {NAME !~ clk_aud_ub}]

opt_design -directive ExploreArea
place_design -directive AltSpreadLogic_high
phys_opt_design
route_design -directive AlternateCLBRouting
phys_opt_design -directive AggressiveExplore
report_utilization -file mu50_util.rpt
report_timing_summary -file mu50_timing.rpt
# the failing paths, one per endpoint, in one short list: slack, logic levels,
# start and end (what to pipeline next, without a run per path)
set fh [open mu50_paths.txt w]
foreach p [get_timing_paths -setup -max_paths 3000 -nworst 1 -slack_lesser_than 0] {
    puts $fh "[get_property SLACK $p] [get_property LOGIC_LEVELS $p] [get_property STARTPOINT_PIN $p] -> [get_property ENDPOINT_PIN $p]"
}
close $fh
report_drc -file mu50_drc.rpt
puts "MU50_WNS [get_property SLACK [get_timing_paths -setup -max_paths 1]]"
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
write_bitstream -force mu50_card.bit
write_source_stamp $REPO $SRC_ENV $SRC_STAMP mu50_card.bit mu50_card.src
write_checkpoint -force mu50_card.dcp
puts "== MU50-CARD-BUILD-DONE =="
