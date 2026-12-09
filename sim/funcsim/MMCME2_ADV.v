// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// MMCME2_ADV — behavioral model for funcsim netlists, IDENTICAL semantics to
// the rl_sim_prims MMCME2_BASE: CLKOUT0..2 come off one quarter-VCO tick
// timebase locked to CLKIN1 (ratio-exact, mutually edge-coherent, a 0-degree
// output rises with the CLKIN rise — the golden hashes depend on that
// coincident-edge relationship), CLKOUTn_PHASE honoured in whole ticks (the
// PSRAM capture clock is CLKOUT2 at 180 deg), CLKOUT3 free-running (the aux
// audio clock, async to the system tree in the real design).
//
// Deliberately ignored: DRP (DADDR/DI/DWE/DEN/DCLK), fine phase shift (PS*),
// CLKIN2/CLKINSEL muxing (CLKIN1 assumed selected), STOPPED outputs.
// The stock Xilinx model hits a Verilator internal error (inout task pins)
// and models none of this more usefully for our purposes.
// =============================================================================
`timescale 1 ps / 1 ps

module MMCME2_ADV #(
    parameter        BANDWIDTH          = "OPTIMIZED",
    parameter real   CLKFBOUT_MULT_F    = 30.0,
    parameter real   CLKFBOUT_PHASE     = 0.0,
    parameter        CLKFBOUT_USE_FINE_PS = "FALSE",
    parameter real   CLKIN1_PERIOD      = 40.690,
    parameter real   CLKIN2_PERIOD      = 0.0,
    parameter real   CLKOUT0_DIVIDE_F   = 20.0,
    parameter real   CLKOUT0_DUTY_CYCLE = 0.5,
    parameter real   CLKOUT0_PHASE      = 0.0,
    parameter        CLKOUT0_USE_FINE_PS = "FALSE",
    parameter int    CLKOUT1_DIVIDE     = 20,
    parameter real   CLKOUT1_DUTY_CYCLE = 0.5,
    parameter real   CLKOUT1_PHASE      = 0.0,
    parameter        CLKOUT1_USE_FINE_PS = "FALSE",
    parameter int    CLKOUT2_DIVIDE     = 20,
    parameter real   CLKOUT2_DUTY_CYCLE = 0.5,
    parameter real   CLKOUT2_PHASE      = 0.0,
    parameter        CLKOUT2_USE_FINE_PS = "FALSE",
    parameter int    CLKOUT3_DIVIDE     = 1,
    parameter real   CLKOUT3_DUTY_CYCLE = 0.5,
    parameter real   CLKOUT3_PHASE      = 0.0,
    parameter        CLKOUT3_USE_FINE_PS = "FALSE",
    parameter        CLKOUT4_CASCADE    = "FALSE",
    parameter int    CLKOUT4_DIVIDE     = 1,
    parameter real   CLKOUT4_DUTY_CYCLE = 0.5,
    parameter real   CLKOUT4_PHASE      = 0.0,
    parameter        CLKOUT4_USE_FINE_PS = "FALSE",
    parameter int    CLKOUT5_DIVIDE     = 1,
    parameter real   CLKOUT5_DUTY_CYCLE = 0.5,
    parameter real   CLKOUT5_PHASE      = 0.0,
    parameter        CLKOUT5_USE_FINE_PS = "FALSE",
    parameter int    CLKOUT6_DIVIDE     = 1,
    parameter real   CLKOUT6_DUTY_CYCLE = 0.5,
    parameter real   CLKOUT6_PHASE      = 0.0,
    parameter        CLKOUT6_USE_FINE_PS = "FALSE",
    parameter        COMPENSATION       = "ZHOLD",
    parameter int    DIVCLK_DIVIDE      = 1,
    parameter real   REF_JITTER1        = 0.01,
    parameter real   REF_JITTER2        = 0.01,
    parameter        SS_EN              = "FALSE",
    parameter        SS_MODE            = "CENTER_HIGH",
    parameter int    SS_MOD_PERIOD      = 10000,
    parameter        STARTUP_WAIT       = "FALSE"
) (
    input  wire        CLKFBIN,
    output wire        CLKFBOUT, CLKFBOUTB, CLKFBSTOPPED,
    input  wire        CLKIN1, CLKIN2, CLKINSEL,
    output wire        CLKINSTOPPED,
    output reg         CLKOUT0, CLKOUT1, CLKOUT2, CLKOUT3,
    output wire        CLKOUT0B, CLKOUT1B, CLKOUT2B, CLKOUT3B,
    output wire        CLKOUT4, CLKOUT5, CLKOUT6,
    input  wire [6:0]  DADDR,
    input  wire        DCLK, DEN,
    input  wire [15:0] DI,
    output wire [15:0] DO,
    output wire        DRDY,
    input  wire        DWE,
    output reg         LOCKED,
    input  wire        PSCLK, PSEN, PSINCDEC,
    output wire        PSDONE,
    input  wire        PWRDWN, RST
);
    // note: CLKIN1_PERIOD is in ns; sim timescale here is ps
    localparam real CLKIN_PS = CLKIN1_PERIOD * 1000.0;
    localparam real VCO_PER  = CLKIN_PS * DIVCLK_DIVIDE / CLKFBOUT_MULT_F;
    localparam int  NTICK    = int'(4.0 * CLKFBOUT_MULT_F / DIVCLK_DIVIDE);   // quarter-VCO ticks per CLKIN period
    localparam int  T0 = int'(4.0 * CLKOUT0_DIVIDE_F);
    localparam int  T1 = 4 * CLKOUT1_DIVIDE;
    localparam int  T2 = 4 * CLKOUT2_DIVIDE;
    localparam int  O0 = int'(CLKOUT0_PHASE / 360.0 * T0);   // int'() rounds to nearest
    localparam int  O1 = int'(CLKOUT1_PHASE / 360.0 * T1);
    localparam int  O2 = int'(CLKOUT2_PHASE / 360.0 * T2);
    localparam real P3 = VCO_PER * CLKOUT3_DIVIDE;

    initial begin
        CLKOUT0 = 0; CLKOUT1 = 0; CLKOUT2 = 0; LOCKED = 0;
        #5_000_000 LOCKED = 1;                  // ~5 us "lock"
    end
    initial begin
        CLKOUT3 = 0;
        forever #(P3 / 2.0) CLKOUT3 = ~CLKOUT3;
    end

    // only ticks on which some output changes cost a wake-up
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
                CLKOUT0 = n0; CLKOUT1 = n1; CLKOUT2 = n2;   // coincident edges share a time step
            end
            c0 = (c0 + 1) % T0; c1 = (c1 + 1) % T1; c2 = (c2 + 1) % T2;
            acc = acc + CLKIN_PS / NTICK;
        end
    end

    assign CLKFBOUT = 1'b0;                     // FB loop unused by the model
    assign CLKFBOUTB = 1'b0;
    assign CLKFBSTOPPED = 1'b0;
    assign CLKINSTOPPED = 1'b0;
    assign CLKOUT0B = ~CLKOUT0;
    assign CLKOUT1B = ~CLKOUT1;
    assign CLKOUT2B = ~CLKOUT2;
    assign CLKOUT3B = ~CLKOUT3;
    assign CLKOUT4 = 1'b0; assign CLKOUT5 = 1'b0; assign CLKOUT6 = 1'b0;
    assign DO = 16'h0; assign DRDY = 1'b0; assign PSDONE = 1'b0;
endmodule
