# SPDX-License-Identifier: GPL-2.0-or-later
# probe_awe32.tcl: out-of-context run of the AWE32 sound path (awe32_probe:
# emu8k_voice, swp00_wcache, emu8k_fxu) on the XC7S50 at 64.512 MHz.
# Prints AWE_BRAM36/AWE_BRAM18/AWE_LUT/AWE_DSP/AWE_WNS. No bitstream.
set REPO [file normalize [file dirname [info script]]/../..]
set PART xc7s50csga324-2
set_msg_config -id {Synth 8-4445} -new_severity ERROR
foreach f [glob $REPO/hdl/awe32/tables/*.hex] { file copy -force $f [file tail $f] }
read_verilog -sv $REPO/hdl/awe32/emu8k_voice.sv
read_verilog -sv $REPO/hdl/awe32/emu8k_fxu.sv
read_verilog -sv $REPO/hdl/mu50/swp00_wcache.sv
read_verilog -sv $REPO/hdl/awe32/awe32_probe.sv
synth_design -top awe32_probe -part $PART -mode out_of_context -verilog_define SYNTHESIS -include_dirs [list $REPO/hdl/awe32/tables] \
    -directive AreaOptimized_high -resource_sharing on
create_clock -name clk_sys -period 15.500 [get_ports clk]
report_utilization -hierarchical -hierarchical_depth 3 -file awe32_util_hier.rpt
source $REPO/build/common/rom_check.tcl
assert_rom_bram u_v/ 6
assert_bram_present u_fx/ 12
opt_design
place_design
phys_opt_design
route_design
report_timing_summary -max_paths 20 -file awe32_timing.rpt
report_utilization -file awe32_util.rpt
set nb [llength [get_cells -hier -filter {REF_NAME =~ RAMB36E1}]]
set nb18 [llength [get_cells -hier -filter {REF_NAME =~ RAMB18E1}]]
set nl [llength [get_cells -hier -filter {REF_NAME =~ LUT*}]]
set nlr [llength [get_cells -hier -filter {REF_NAME =~ RAM32* || REF_NAME =~ RAM64* || REF_NAME =~ RAM128* || REF_NAME =~ RAM256*}]]
set nd [llength [get_cells -hier -filter {REF_NAME =~ DSP48E1}]]
set nf [llength [get_cells -hier -filter {REF_NAME =~ FD*}]]
puts "AWE_BRAM36 $nb  AWE_BRAM18 $nb18"
puts "AWE_LUT $nl  AWE_LUTRAM $nlr  AWE_FF $nf  AWE_DSP $nd"
puts "AWE_WNS [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]"
foreach {tag inst} {V u_v FX u_fx C u_c} {
    set p [get_timing_paths -max_paths 1 -nworst 1 -setup -to [get_cells -hier -filter "NAME =~ $inst/*"]]
    if {[llength $p]} { puts "AWE_WNS_$tag [get_property SLACK $p]  [get_property NAME [get_property STARTPOINT_PIN $p]] -> [get_property NAME [get_property ENDPOINT_PIN $p]]" }
}
report_timing -max_paths 10 -nworst 1 -to [get_cells -hier -filter {NAME =~ u_v/*}] -file awe32_timing_voice.rpt
