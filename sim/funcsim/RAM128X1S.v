// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// RAM128X1S — own-written behavioural model for funcsim netlists: 128 x 1
// single-port distributed RAM, synchronous write, asynchronous read.
// Address pins are A0..A6, as the unisim declares them.
`timescale 1 ps / 1 ps
module RAM128X1S #(
    parameter [127:0] INIT = 128'h0,
    parameter [0:0]   IS_WCLK_INVERTED = 1'b0
) (
    output wire O,
    input  wire A0, A1, A2, A3, A4, A5, A6,
    input  wire D, WCLK, WE
);
    reg [127:0] mem = INIT;
    wire [6:0] a = {A6, A5, A4, A3, A2, A1, A0};
    wire wclk_i = WCLK ^ IS_WCLK_INVERTED;
    always @(posedge wclk_i) if (WE) mem[a] <= D;
    assign O = mem[a];
endmodule
