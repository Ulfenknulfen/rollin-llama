// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// RAM64X1D: behavioral model for the gate-level sims (2-state).
`timescale 1ps/1ps
module RAM64X1D #(parameter [63:0] INIT = 64'h0,
                  parameter [0:0] IS_WCLK_INVERTED = 1'b0)
   (output DPO, SPO, input A0, A1, A2, A3, A4, A5,
    input D, DPRA0, DPRA1, DPRA2, DPRA3, DPRA4, DPRA5, WCLK, WE);
    wire clk = WCLK ^ IS_WCLK_INVERTED;
    reg [63:0] mem = INIT;
    wire [5:0] a    = {A5, A4, A3, A2, A1, A0};
    wire [5:0] dpra = {DPRA5, DPRA4, DPRA3, DPRA2, DPRA1, DPRA0};
    assign SPO = mem[a];
    assign DPO = mem[dpra];
    always @(posedge clk) if (WE) mem[a] <= D;
endmodule
