# SPDX-License-Identifier: GPL-2.0-or-later
# build_awe32.tcl: Rollin' Llama CARD bitstream, Creative AWE32 persona
# (rl_top_awe32): the EMU8000 sound path (hdl/awe32: emu8k_voice, emu8k_fxu,
# the MU50's wave cache) and the card shell. The RP2040 runs the driver.
# XC7S50-2CSGA324, production pinout (board/rl_sc55_common.xdc).
# Run from an empty build dir; REPO = the rollin-llama checkout. The sound ROM
# and the bank's samples are pushed by the firmware at boot.
set REPO [file normalize [file dirname [info script]]/../..]
source $REPO/build/common/source_stamp.tcl
set SRC_ENV {}
set SRC_STAMP [source_stamp $REPO $SRC_ENV]
set PART xc7s50csga324-2

# a missing $readmemh file is an error, not a warning
set_msg_config -id {Synth 8-4445} -new_severity ERROR
# Vivado resolves $readmemh relative to the run directory: stage the tables here
foreach f [glob $REPO/hdl/awe32/tables/*.hex] { file copy -force $f [file tail $f] }

read_verilog -sv $REPO/hdl/awe32/emu8k_voice.sv
read_verilog -sv $REPO/hdl/awe32/emu8k_fxu.sv
read_verilog -sv $REPO/hdl/mu50/swp00_wcache.sv
read_verilog -sv $REPO/hdl/awe32/awe32_card.sv

read_verilog -sv $REPO/hdl/card/rl_psram_ctrl.sv
read_verilog -sv $REPO/hdl/card/rl_psram_bridge.sv
read_verilog -sv $REPO/hdl/card/rl_afifo.sv
read_verilog -sv $REPO/hdl/card/rl_bulk_rx.sv
read_verilog -sv $REPO/hdl/card/rl_uart.sv
read_verilog -sv $REPO/hdl/card/rl_audio_stream.sv
read_verilog -sv $REPO/hdl/card/rl_i2s_tx.sv
read_verilog -sv $REPO/hdl/card/rl_dac_gain.sv
read_verilog -sv $REPO/hdl/card/rl_vol_rom.sv
read_verilog -sv $REPO/hdl/card/rl_analog_stage.sv
read_verilog -sv $REPO/hdl/card/rl_analog_coef.sv
read_verilog -sv $REPO/hdl/card/rl_clkgen.sv
read_verilog -sv $REPO/hdl/awe32/rl_top_awe32.sv

read_xdc $REPO/board/rl_sc55_common.xdc

synth_design -top rl_top_awe32 -part $PART \
    -include_dirs [list $REPO/hdl/awe32/tables] \
    -verilog_define SYNTHESIS \
    -directive AreaOptimized_high -resource_sharing on -control_set_opt_threshold 16
report_utilization -hierarchical -hierarchical_depth 4 -file awe32_util_hier.rpt
set nb [llength [get_cells -hier -filter {REF_NAME =~ RAMB36E1}]]
set nb18 [llength [get_cells -hier -filter {REF_NAME =~ RAMB18E1}]]
puts "AWE32_BRAM36 $nb  AWE32_BRAM18 $nb18"
source $REPO/build/common/rom_check.tcl
assert_rom_bram u_core/u_v/ 6          ;# the voice tables (B-spline, pitch, volume, shapes, filter)
assert_bram_present u_core/u_fx/ 12    ;# reverb and chorus memory
assert_bram_present u_core/u_c/ 2      ;# the wave cache
assert_lut_floor u_core/u_v 3000       ;# the voice engine; its LUT-ROM tables would collapse it

set_clock_groups -asynchronous \
    -group [get_clocks clk_aud_ub] \
    -group [get_clocks -filter {NAME !~ clk_aud_ub}]

opt_design -directive ExploreArea
place_design -directive AltSpreadLogic_high
phys_opt_design
route_design -directive AlternateCLBRouting
phys_opt_design -directive AggressiveExplore
report_utilization -file awe32_util.rpt
report_timing_summary -file awe32_timing.rpt
set fh [open awe32_paths.txt w]
foreach p [get_timing_paths -setup -max_paths 3000 -nworst 1 -slack_lesser_than 0] {
    puts $fh "[get_property SLACK $p] [get_property LOGIC_LEVELS $p] [get_property STARTPOINT_PIN $p] -> [get_property ENDPOINT_PIN $p]"
}
close $fh
report_drc -file awe32_drc.rpt
puts "AWE32_WNS [get_property SLACK [get_timing_paths -setup -max_paths 1]]"
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
write_bitstream -force awe32_card.bit
write_source_stamp $REPO $SRC_ENV $SRC_STAMP awe32_card.bit awe32_card.src
write_checkpoint -force awe32_card.dcp
puts "== AWE32-CARD-BUILD-DONE =="
