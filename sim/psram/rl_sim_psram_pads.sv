// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// rl_sim_psram_pads.sv — one rl_sim_psram behind the FPGA's PAD DELAYS.
// =============================================================================
// RTL and funcsim netlists have zero-delay pads, which makes the read round
// trip (pad clock out -> tACLK -> data back in) shorter than on silicon and
// hides capture-phase / RD_LAT mistakes. This wrapper puts the routed design's
// own numbers back as transport delays:
//   d_out  clk_ps edge at the OLOGIC -> signal at the chip (Tco + OBUF + trace)
//   d_in   chip pin -> ILOGIC D (trace + IBUF)
// Both are run-time variables (hierarchical write at time 0) so one build can
// be swept across corners. Slow / fast process corners of the routed sc55mk2
// build: d_out 2.59 / 1.06 ns, d_in 0.94 / 0.17 ns (+ ~0.1 ns of trace each).
// =============================================================================
module rl_sim_psram_pads #(
    parameter int    HALF      = 0,
    parameter string INIT_FILE = "",
    parameter int    INIT_WORDS = 2097152,
    parameter int    INIT_OFFSET = 0,
    parameter real   T_ACLK    = 3.0,
    parameter real   T_KOH     = 1.5,
    parameter bit    START_QPI = 1'b0,
    parameter real   D_OUT     = 0.0,
    parameter real   D_IN      = 0.0
) (
    input  wire       clk,
    input  wire       ce_n,
    inout  wire [3:0] sio
);
    real d_out = D_OUT, d_in = D_IN;

    logic       clk_c = 1'b0, ce_c = 1'b1;
    logic [3:0] to_chip = 4'h0;
    always @(clk)  clk_c   <= #(d_out) clk;
    always @(ce_n) ce_c    <= #(d_out) ce_n;
    always @(sio)  to_chip <= #(d_out) sio;

    wire [3:0] sio_c;
    rl_sim_psram #(.HALF(HALF), .INIT_FILE(INIT_FILE), .INIT_WORDS(INIT_WORDS), .INIT_OFFSET(INIT_OFFSET), .T_ACLK(T_ACLK), .T_KOH(T_KOH),
                   .START_QPI(START_QPI)) chip (.clk(clk_c), .ce_n(ce_c), .sio(sio_c));
    // towards the chip only while it is not driving (the FPGA is hi-Z then anyway)
    assign sio_c = chip.oe ? 4'bz : to_chip;

    logic       oe_p = 1'b0;
    logic [3:0] out_p = 4'h0;
    always @(chip.oe)  oe_p  <= #(d_in) chip.oe;
    always @(chip.out) out_p <= #(d_in) chip.out;
    assign sio = oe_p ? out_p : 4'bz;
endmodule
