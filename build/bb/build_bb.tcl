# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# build_bb.tcl — Rollin' Llama CARD bitstream, BB_BTS + BB_Beep + OPL3
# + FB01 personas (rl_top_bb: the BeepBlaster 2.0, hdl/bb, an OPL3, hdl/opl3,
# and a Yamaha FB-01, hdl/fb01). One bitstream for all four: the select register picks the persona.
# XC7S50-2CSGA324, production pinout (board/rl_sc55_common.xdc).
# Run from a build dir; REPO = the rollin-llama checkout. The firmware ROM
# (hdl/bb/bb_fw.mem) and the FIR coefficients (hdl/bb/bb_fir.mem) are copied
# and the FB-01's (hdl/fb01/fb_fir.mem)
# into the run dir because Vivado resolves $readmemh relative to it.
set REPO [file normalize [file dirname [info script]]/../..]
source $REPO/build/common/source_stamp.tcl
set SRC_ENV {}
set SRC_STAMP [source_stamp $REPO $SRC_ENV]
set PART xc7s50csga324-2

# staging guard: a missing $readmemh file is only a CRITICAL WARNING, the ROM
# initialises to zero and the block RAMs are deleted
set_msg_config -id {Synth 8-4445} -new_severity ERROR
file copy -force $REPO/hdl/bb/bb_fw.mem  ./bb_fw.mem
file copy -force $REPO/hdl/bb/bb_fir.mem ./bb_fir.mem
file copy -force $REPO/hdl/fb01/fb_fir.mem ./fb_fir.mem

read_verilog -sv $REPO/hdl/bb/bb_mcu.sv
read_verilog -sv $REPO/hdl/bb/bb_core.sv

# the OPL3 (gtaylormb/opl3_fpga, LGPL-3.0-or-later: hdl/opl3/README.md); the
# package first
read_verilog -sv $REPO/hdl/opl3/vendor/opl3_pkg.sv
foreach f [lsort [glob $REPO/hdl/opl3/vendor/*.sv]] {
    if {[file tail $f] ne "opl3_pkg.sv"} { read_verilog -sv $f }
}
read_verilog -sv $REPO/hdl/opl3/rl_opl3_lpf.sv
read_verilog -sv $REPO/hdl/opl3/rl_opl3.sv

# the FB-01: the Z80 (TV80) and the YM2164 (IKAOPM), hdl/fb01/README.md
foreach f [lsort [glob $REPO/hdl/fb01/tv80/*.v $REPO/hdl/fb01/ikaopm/*.v]] { read_verilog $f }
read_verilog -sv $REPO/hdl/fb01/fb_cpu.sv
read_verilog -sv $REPO/hdl/fb01/rl_fb01_src.sv
read_verilog -sv $REPO/hdl/fb01/rl_fb01.sv
read_verilog -sv $REPO/hdl/fb01/fb_ram_dump.sv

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
read_verilog -sv $REPO/hdl/card/rl_clkgen.sv
read_verilog -sv $REPO/hdl/card/rl_top_bb.sv

read_xdc $REPO/board/rl_sc55_common.xdc

synth_design -top rl_top_bb -part $PART \
    -verilog_define SYNTHESIS -no_srlextract \
    -directive AreaOptimized_high -resource_sharing on -control_set_opt_threshold 16
set nb [llength [get_cells -hier -filter {REF_NAME =~ RAMB36E1}]]
set nb18 [llength [get_cells -hier -filter {REF_NAME =~ RAMB18E1}]]
puts "BB_BRAM36 $nb BB_BRAM18 $nb18"
source $REPO/build/common/rom_check.tcl
assert_rom_bram u_core/pd1_reg 8   ;# the firmware ROM (Vivado names its blocks after the read register pd1): 8 x RAMB36, initialised
assert_bram_present u_fb01/rom 8  ;# the FB-01's program ROM, pushed at boot: empty in the bitstream
assert_bram_present u_fb01/ram 4

opt_design -directive ExploreArea
# Default placement, not AltSpreadLogic_high: spreading the logic over the
# whole die touches more configuration frames, and the compressed bitstream
# grew past the 1.5 MB slot with the OPL3 in it (1,601,568 bytes; Default
# 1,174,115 bytes, WNS 0.621 ns, Vivado 2025.2).
place_design -directive Default
phys_opt_design
route_design -directive AlternateCLBRouting
phys_opt_design
report_utilization -file bb_util.rpt
report_utilization -hierarchical -file bb_hier.rpt
report_timing_summary -file bb_timing.rpt
report_drc -file bb_drc.rpt
puts "BB_WNS [get_property SLACK [get_timing_paths -setup -max_paths 1]]"
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
write_bitstream -force bb_card.bit
write_source_stamp $REPO $SRC_ENV $SRC_STAMP bb_card.bit bb_card.src
write_checkpoint -force bb_card.dcp
puts "== BB-CARD-BUILD-DONE =="
