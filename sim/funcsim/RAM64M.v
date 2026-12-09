// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// RAM64M: behavioral model for the gate-level sims (2-state).
`timescale 1ps/1ps
module RAM64M #(parameter [63:0] INIT_A = 64'h0, INIT_B = 64'h0,
                parameter [63:0] INIT_C = 64'h0, INIT_D = 64'h0,
                parameter [0:0] IS_WCLK_INVERTED = 1'b0)
   (output DOA, DOB, DOC, DOD,
    input [5:0] ADDRA, ADDRB, ADDRC, ADDRD,
    input DIA, DIB, DIC, DID,
    input WCLK, WE);
    wire clk = WCLK ^ IS_WCLK_INVERTED;
    reg [63:0] ma = INIT_A, mb = INIT_B, mc = INIT_C, md = INIT_D;
    assign DOA = ma[ADDRA];
    assign DOB = mb[ADDRB];
    assign DOC = mc[ADDRC];
    assign DOD = md[ADDRD];
    always @(posedge clk) if (WE) begin
        ma[ADDRD] <= DIA; mb[ADDRD] <= DIB;
        mc[ADDRD] <= DIC; md[ADDRD] <= DID;
    end
endmodule
