// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// rl_sim_prims.sv — behavioral stand-ins for the Xilinx primitives the card
// top instantiates, for Verilator (--timing) functional simulation ONLY.
// Never given to Vivado (unisims are real there).
//
// MMCME2_BASE: CLKOUT0..2 from one quarter-VCO tick timebase locked to CLKIN:
//   ratio-exact, mutually edge-coherent, phase honoured in whole ticks. Real
//   clock legality is Vivado's job; this is the functional picture.
// ODDR: behavioural SAME_EDGE (D1 after the rising edge, D2 after the falling).
// BUFG: wire. IBUF: wire. OBUFT: tristate driver.
// =============================================================================

module MMCME2_BASE #(
    parameter        BANDWIDTH          = "OPTIMIZED",
    parameter real   CLKIN1_PERIOD      = 40.690,
    parameter int    DIVCLK_DIVIDE      = 1,
    parameter real   CLKFBOUT_MULT_F    = 30.0,
    parameter real   CLKFBOUT_PHASE     = 0.0,
    parameter real   CLKOUT0_DIVIDE_F   = 20.0,
    parameter real   CLKOUT0_DUTY_CYCLE = 0.5,
    parameter real   CLKOUT0_PHASE      = 0.0,
    parameter int    CLKOUT1_DIVIDE     = 20,
    parameter real   CLKOUT1_DUTY_CYCLE = 0.5,
    parameter real   CLKOUT1_PHASE      = 0.0,
    parameter int    CLKOUT2_DIVIDE     = 20,
    parameter real   CLKOUT2_DUTY_CYCLE = 0.5,
    parameter real   CLKOUT2_PHASE      = 0.0,
    parameter int    CLKOUT3_DIVIDE     = 100,
    parameter        STARTUP_WAIT       = "FALSE"
) (
    input  wire CLKIN1, CLKFBIN, PWRDWN, RST,
    output wire CLKFBOUT, CLKFBOUTB,   // FB loop closed externally; held 0 here
    output reg  CLKOUT0, CLKOUT1, CLKOUT2, CLKOUT3,
    output wire CLKOUT4, CLKOUT5, CLKOUT6,
    output wire CLKOUT0B, CLKOUT1B, CLKOUT2B, CLKOUT3B,
    output reg  LOCKED
);
    // CLKOUT0..2 come off ONE timebase: quarter-VCO ticks, 4*MULT of them per
    // CLKIN period, re-locked to every CLKIN rising edge. An output of divide
    // D has a period of 4*D ticks, so every output edge is a tick and outputs
    // that should coincide DO coincide, in the same simulation time step — the
    // PSRAM interface clock is an exact 2x/3x of clk_sys and the two domains
    // talk synchronously. CLKOUTn_PHASE shifts an output by whole ticks
    // (90 deg / D resolution). At tick 0 (the CLKIN rising edge) a 0-degree
    // output RISES, which is the coincident-edge relationship the mt32
    // ctrl<->root crossing (and its golden hash) was recorded with.
    // Requires 4*D integral for every used output (true for every config:
    // 18, 16, 8, 6, and fractional x.25/x.5/x.75 dividers).
    localparam real VCO_PER = CLKIN1_PERIOD * DIVCLK_DIVIDE / CLKFBOUT_MULT_F;
    localparam int  NTICK   = int'(4.0 * CLKFBOUT_MULT_F / DIVCLK_DIVIDE);   // ticks per CLKIN period
    localparam int  T0 = int'(4.0 * CLKOUT0_DIVIDE_F);
    localparam int  T1 = 4 * CLKOUT1_DIVIDE;
    localparam int  T2 = 4 * CLKOUT2_DIVIDE;
    localparam int  O0 = int'(CLKOUT0_PHASE / 360.0 * T0);   // int'() rounds to nearest
    localparam int  O1 = int'(CLKOUT1_PHASE / 360.0 * T1);
    localparam int  O2 = int'(CLKOUT2_PHASE / 360.0 * T2);
    localparam real P3 = VCO_PER * CLKOUT3_DIVIDE;

    initial begin
        CLKOUT0 = 0; CLKOUT1 = 0; CLKOUT2 = 0; LOCKED = 0;
        #5000 LOCKED = 1;                       // ~5 us "lock"
    end
    // CLKOUT3 (aux audio clock): functionally ASYNC to the system tree in the
    // real design (gray+2FF crossings only), so a free-running generator with
    // no phase relationship is the honest model.
    initial begin
        CLKOUT3 = 0;
        forever #(P3 / 2.0) CLKOUT3 = ~CLKOUT3;
    end

    // Only ticks on which some output actually changes cost a wake-up: the idle
    // ticks in between are folded into one delay.
    int c0 = 0, c1 = 0, c2 = 0, tk;
    logic n0, n1, n2;
    real acc;
    always @(posedge CLKIN1) begin
        acc = 0.0;
        for (tk = 0; tk < NTICK; tk++) begin
            n0 = ((c0 + T0 - O0) % T0) < (T0 / 2);
            n1 = ((c1 + T1 - O1) % T1) < (T1 / 2);
            n2 = ((c2 + T2 - O2) % T2) < (T2 / 2);
            if (n0 !== CLKOUT0 || n1 !== CLKOUT1 || n2 !== CLKOUT2) begin
                if (acc > 0.0) #(acc);
                acc = 0.0;
                // blocking, all three in one step: coincident edges share a time step
                CLKOUT0 = n0; CLKOUT1 = n1; CLKOUT2 = n2;
            end
            c0 = (c0 + 1) % T0; c1 = (c1 + 1) % T1; c2 = (c2 + 1) % T2;
            acc = acc + CLKIN1_PERIOD / NTICK;
        end
    end

    assign CLKFBOUT = 1'b0; assign CLKFBOUTB = 1'b0;
    assign CLKOUT4 = 1'b0; assign CLKOUT5 = 1'b0; assign CLKOUT6 = 1'b0;
    assign CLKOUT0B = 1'b0; assign CLKOUT1B = 1'b0;
    assign CLKOUT2B = 1'b0; assign CLKOUT3B = 1'b0;
endmodule

module BUFG (input wire I, output wire O);
    assign O = I;
endmodule

module ODDR #(
    parameter DDR_CLK_EDGE = "SAME_EDGE",
    parameter INIT         = 1'b0,
    parameter SRTYPE       = "ASYNC"
) (
    output wire Q,
    input  wire C, CE, D1, D2, R, S
);
    // SAME_EDGE: D1 and D2 are both captured on the rising edge; Q shows D1
    // after it and the captured D2 after the falling edge. (D1=1, D2=0 is
    // plain clock forwarding; D1=0, D2=en is the PSRAM's gated inverted clock.)
    reg q = INIT, d2r = 1'b0;
    always @(posedge C) if (CE) begin q <= D1; d2r <= D2; end
    always @(negedge C) if (CE) q <= d2r;
    assign Q = q;
endmodule

module IBUF (input wire I, output wire O);
    assign O = I;
endmodule

module OBUFT (input wire I, input wire T, output wire O);
    assign O = T ? 1'bz : I;
endmodule
