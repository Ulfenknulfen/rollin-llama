// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
`default_nettype none
// gs_pitch.sv — step' = step x 2^(x/1024):
// Q2.14 mantissa from exp2.hex, octave = x >>> 10 as a shift, product
// (step x mant) >> 14 then shifted, saturated to 32 bits. 3-cycle latency.
module gs_pitch #(parameter EXP2_HEX = "exp2.hex") (
    input  wire        clk,
    input  wire [31:0] step,
    input  wire signed [15:0] x,
    output reg  [31:0] step_out
);
    reg [15:0] rom [0:1023];
    initial $readmemh(EXP2_HEX, rom);
    reg [15:0] m; reg signed [5:0] oct; reg [31:0] st_q;
    reg [47:0] prod; reg signed [5:0] oct_q;
    always_ff @(posedge clk) begin
        m <= rom[x[9:0]]; oct <= x[15:10]; st_q <= step;
        prod <= ({16'b0, st_q} * {32'b0, m}) >> 14; oct_q <= oct;
    end
    wire [63:0] shl = {16'b0, prod} << oct_q;
    wire [47:0] shr = prod >> (-oct_q);
    always_ff @(posedge clk)
        step_out <= (oct_q >= 0) ? ((shl > 64'hffffffff) ? 32'hffffffff : shl[31:0]) : ((shr > 48'hffffffff) ? 32'hffffffff : shr[31:0]);
endmodule

`default_nettype wire
