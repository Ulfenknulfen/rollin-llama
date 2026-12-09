// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// RAM128X1D — own-written behavioural model for funcsim netlists: 128 x 1
// dual-port distributed RAM. Synchronous write at A on WCLK when WE; SPO reads
// A and DPO reads DPRA asynchronously. (The stock 2025.2 model resolves a
// floating WE with a tristate test Verilator rejects.)
`timescale 1 ps / 1 ps
module RAM128X1D #(
    parameter [127:0] INIT = 128'h0,
    parameter [0:0]   IS_WCLK_INVERTED = 1'b0
) (
    output wire DPO, SPO,
    input  wire [6:0] A, DPRA,
    input  wire D, WCLK, WE
);
    reg [127:0] mem = INIT;
    wire wclk_i = WCLK ^ IS_WCLK_INVERTED;
    always @(posedge wclk_i) if (WE) mem[A] <= D;
    assign SPO = mem[A];
    assign DPO = mem[DPRA];
endmodule
