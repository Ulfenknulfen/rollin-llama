# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# rl_sc55_common.xdc: Rollin' Llama card, sc55mk1, sc55mk2 and gs2k personas
# (XC7S50-2CSGA324). Pin LOCs follow the board schematic. clk_sys is 40.96 MHz
# (VCO/18).

set_property CFGBVS VCCO [current_design]
set_property CONFIG_VOLTAGE 3.3 [current_design]

set_property -dict {PACKAGE_PIN C1 IOSTANDARD LVCMOS33} [get_ports {bl_clk}]
set_property -dict {PACKAGE_PIN B1 IOSTANDARD LVCMOS33} [get_ports {bl_cs}]
set_property -dict {PACKAGE_PIN F2 IOSTANDARD LVCMOS33} [get_ports {bl_d[0]}]
set_property -dict {PACKAGE_PIN F1 IOSTANDARD LVCMOS33} [get_ports {bl_d[1]}]
set_property -dict {PACKAGE_PIN E1 IOSTANDARD LVCMOS33} [get_ports {bl_d[2]}]
set_property -dict {PACKAGE_PIN D1 IOSTANDARD LVCMOS33} [get_ports {bl_d[3]}]
set_property -dict {PACKAGE_PIN D18 IOSTANDARD LVCMOS33} [get_ports {clk24m}]
set_property -dict {PACKAGE_PIN L18 IOSTANDARD LVCMOS33} [get_ports {i2s_bck}]
set_property -dict {PACKAGE_PIN M18 IOSTANDARD LVCMOS33} [get_ports {i2s_din}]
set_property -dict {PACKAGE_PIN N18 IOSTANDARD LVCMOS33} [get_ports {i2s_lrck}]
set_property -dict {PACKAGE_PIN J1 IOSTANDARD LVCMOS33} [get_ports {uart_rx_i}]
set_property -dict {PACKAGE_PIN J2 IOSTANDARD LVCMOS33} [get_ports {uart_tx_o}]

# ---- PSRAM pair (2 x APS6404L-SQN) — bank 34 becomes the 1.8 V bank -----------
# Bank 34 carries only the PSRAM nets and runs at VCCO = 1.8 V.
# Balls per the v1.1 board layout: all in package columns 1-2
# (L1 escape, no vias), south edge facing the PSRAMs; each SCLK runs through a
# 22 ohm series resistor. The bulk link + UART use bank 35's
# column-1/2 balls (bl_clk on C1 = MRCC P side); bank 35 is 3.3 V.
set_property -dict {PACKAGE_PIN M2 IOSTANDARD LVCMOS18 SLEW FAST DRIVE 8} [get_ports {ps_clk[0]}]
set_property -dict {PACKAGE_PIN K2 IOSTANDARD LVCMOS18 SLEW FAST DRIVE 8} [get_ports {ps_ce_n[0]}]
set_property -dict {PACKAGE_PIN N1 IOSTANDARD LVCMOS18 SLEW FAST DRIVE 8} [get_ports {ps0_sio[0]}]
set_property -dict {PACKAGE_PIN K1 IOSTANDARD LVCMOS18 SLEW FAST DRIVE 8} [get_ports {ps0_sio[1]}]
set_property -dict {PACKAGE_PIN L1 IOSTANDARD LVCMOS18 SLEW FAST DRIVE 8} [get_ports {ps0_sio[2]}]
set_property -dict {PACKAGE_PIN M1 IOSTANDARD LVCMOS18 SLEW FAST DRIVE 8} [get_ports {ps0_sio[3]}]
set_property -dict {PACKAGE_PIN U1 IOSTANDARD LVCMOS18 SLEW FAST DRIVE 8} [get_ports {ps_clk[1]}]
set_property -dict {PACKAGE_PIN P1 IOSTANDARD LVCMOS18 SLEW FAST DRIVE 8} [get_ports {ps_ce_n[1]}]
set_property -dict {PACKAGE_PIN T1 IOSTANDARD LVCMOS18 SLEW FAST DRIVE 8} [get_ports {ps1_sio[0]}]
set_property -dict {PACKAGE_PIN P2 IOSTANDARD LVCMOS18 SLEW FAST DRIVE 8} [get_ports {ps1_sio[1]}]
set_property -dict {PACKAGE_PIN R1 IOSTANDARD LVCMOS18 SLEW FAST DRIVE 8} [get_ports {ps1_sio[2]}]
set_property -dict {PACKAGE_PIN U2 IOSTANDARD LVCMOS18 SLEW FAST DRIVE 8} [get_ports {ps1_sio[3]}]

# ---- clocks -----------------------------------------------------------------
create_clock -period 40.690 -name clk245 [get_ports clk24m]
create_clock -period 25.000 -name blclk  [get_ports bl_clk]   ;# 40 MHz nibble clock (PIO at 80 MHz)

# ---- bulk-link input timing -------------------------------------------------
# The RP2040's bulk_link PIO (80 MHz) launches bl_d on the same instruction
# that drives bl_clk LOW; the clock rises one PIO cycle (12.5 ns) later and
# the data holds until the next out — so bl_d is valid from 12.5 ns before
# each rising bl_clk edge to 12.5 ns after it. Model that as a falling-edge launch
# with +/-4 ns of source/board skew. Without these lines the pad->FF capture
# paths are UNCONSTRAINED (slack inf), their internal skew is placement luck,
# and a bad placement samples wrong nibbles (a deterministic push-hash
# mismatch). With the window constrained, a build that cannot sample cleanly
# fails timing instead.
set_input_delay -clock blclk -clock_fall -max  4.0 [get_ports {bl_d[*]}]
set_input_delay -clock blclk -clock_fall -min -4.0 [get_ports {bl_d[*]}]
# bl_cs is firmware bit-banged and only moves while the PIO clock is idle
# (frame boundaries): its assert is the framer's async reset, its deassert is
# followed by a firmware-scale gap before the first edge. No synchronous
# window exists to time it against.
set_false_path -from [get_ports bl_cs]
# The sys MMCM is rooted at clk245 (single-crystal architecture), so its
# generated clocks share a primary with the raw audio/mclk domain — but all
# sys<->mclk crossings go through the async-safe gray/2FF CDCs, so the domains
# stay declared asynchronous. The RP2040-mastered bulk link is its own domain
# (crossed via rl_afifo).
set_clock_groups -asynchronous \
    -group [get_clocks {clk_sys_ub clk_ps_ub clk_cap_ub}] \
    -group [get_clocks clk245] \
    -group [get_clocks -include_generated_clocks blclk]
# Bound the sys↔245 gray/2FF data paths (elastic FIFO pointers, and any
# future LUTRAM crossing). 24.4 ns = one clk_sys period at 40.96 MHz; do
# not copy the mt32 20.345 ns bound (that is a 49.152 MHz period).
set_max_delay -datapath_only -from [get_clocks clk_sys_ub] -to [get_clocks clk245]     24.4
set_max_delay -datapath_only -from [get_clocks clk245]     -to [get_clocks clk_sys_ub] 24.4

# ---- PSRAM pad clocks + IO timing (APS6404L-SQN datasheet rev 4.0) ------------
# Pad clock = clk_ps INVERTED through an ODDR (rises mid-cycle): outputs launch
# on clk_ps rising and are sampled by the chip half a cycle later.
#   chip inputs : tSP 2.0 / tHD 2.0 (CE#: tCSP 2.5), +0.2 ns board skew
#   chip outputs: valid tACLK 5.5 max after the pad clock FALLS, held tKOH 1.5
# Reads are captured by the clk_ps_cap IOB flops; the round trip (pad clock out,
# tACLK, data back) is longer than one clk_ps period, which rl_psram_ctrl's
# RD_LAT absorbs — hence the SETUP multicycle on the capture path. NO hold
# multicycle: a new nibble arrives every cycle, so the hold check must stay on
# the capture edge before the setup edge (a "-hold 1" here moves it a period
# away and hides real hold failures). The
# capture phase (rl_clkgen PS_CAP_PHASE_DEG, set per top) is chosen from the
# setup/hold slack of this path across both corners.
create_generated_clock -name ps_clk0 -source [get_pins u_bridge/u_ctrl/g_clk[0].u_ck/C] \
    -divide_by 1 -invert [get_ports {ps_clk[0]}]
create_generated_clock -name ps_clk1 -source [get_pins u_bridge/u_ctrl/g_clk[1].u_ck/C] \
    -divide_by 1 -invert [get_ports {ps_clk[1]}]
set_output_delay -clock ps_clk0 -max  2.7 [get_ports {ps_ce_n[0]}]
set_output_delay -clock ps_clk0 -min -2.2 [get_ports {ps_ce_n[0]}]
set_output_delay -clock ps_clk1 -max  2.7 [get_ports {ps_ce_n[1]}]
set_output_delay -clock ps_clk1 -min -2.2 [get_ports {ps_ce_n[1]}]
set_output_delay -clock ps_clk0 -max  2.2 [get_ports {ps0_sio[*]}]
set_output_delay -clock ps_clk0 -min -2.2 [get_ports {ps0_sio[*]}]
set_output_delay -clock ps_clk1 -max  2.2 [get_ports {ps1_sio[*]}]
set_output_delay -clock ps_clk1 -min -2.2 [get_ports {ps1_sio[*]}]
set_input_delay  -clock ps_clk0 -clock_fall -max 5.7 [get_ports {ps0_sio[*]}]
set_input_delay  -clock ps_clk0 -clock_fall -min 1.3 [get_ports {ps0_sio[*]}]
set_input_delay  -clock ps_clk1 -clock_fall -max 5.7 [get_ports {ps1_sio[*]}]
set_input_delay  -clock ps_clk1 -clock_fall -min 1.3 [get_ports {ps1_sio[*]}]
# Output ENABLES switch on a cycle before any data is launched and off six clocks
# before the chip drives (rl_psram_ctrl): one extra cycle for the OBUFT T path.
set_multicycle_path 2 -setup -from [get_cells -hier -filter {NAME =~ *u_ctrl/st?_r_reg*}] -to [get_ports {ps0_sio[*] ps1_sio[*]}]
set_multicycle_path 1 -hold  -from [get_cells -hier -filter {NAME =~ *u_ctrl/st?_r_reg*}] -to [get_ports {ps0_sio[*] ps1_sio[*]}]
set_multicycle_path 2 -setup -from [get_clocks {ps_clk0 ps_clk1}] -to [get_clocks clk_cap_ub]

# ---- low-speed service pins -------------------------------------------------
set_false_path -to   [get_ports {uart_tx_o i2s_bck i2s_lrck i2s_din}]
set_false_path -from [get_ports uart_rx_i]

