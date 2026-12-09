// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
`default_nettype none
// gs_exp2.sv — 2^(x/1024) for signed x: Q2.14 mantissa from a 1024-entry
// table (exp2.hex, tools/gs2k_mktables.py) and the octave as a signed shift.
// atten_gain: for an attenuation a >= 0 returns the Q1.15 linear gain
// (32768 = unity; 0 at or beyond 16384 = -96 dB). 2-cycle latency.
module gs_exp2 #(parameter EXP2_HEX = "exp2.hex") (
    input  wire        clk,
    input  wire signed [15:0] atten,      // >= 0
    output reg  [15:0] gain
);
    reg [15:0] rom [0:1023];
    initial $readmemh(EXP2_HEX, rom);
    wire signed [15:0] x = -atten;
    reg [15:0] m; reg [4:0] sh; reg silent;
    always_ff @(posedge clk) begin
        m <= rom[x[9:0]]; sh <= (-(x >>> 10)); silent <= (atten >= 16'sd16384) || (atten < 0);
        gain <= silent ? 16'd0 : ({m, 1'b0} >> sh);
    end
endmodule

`default_nettype wire
