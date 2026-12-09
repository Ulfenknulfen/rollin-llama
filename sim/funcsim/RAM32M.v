// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// RAM32M: behavioral model for the gate-level sims (2-state).
`timescale 1ps/1ps
module RAM32M #(parameter [63:0] INIT_A = 64'h0, INIT_B = 64'h0,
                parameter [63:0] INIT_C = 64'h0, INIT_D = 64'h0,
                parameter [0:0] IS_WCLK_INVERTED = 1'b0)
   (output [1:0] DOA, DOB, DOC, DOD,
    input [4:0] ADDRA, ADDRB, ADDRC, ADDRD,
    input [1:0] DIA, DIB, DIC, DID,
    input WCLK, WE);
    wire clk = WCLK ^ IS_WCLK_INVERTED;
    reg [63:0] ma = INIT_A, mb = INIT_B, mc = INIT_C, md = INIT_D;
    assign DOA = {ma[{ADDRA,1'b1}], ma[{ADDRA,1'b0}]};
    assign DOB = {mb[{ADDRB,1'b1}], mb[{ADDRB,1'b0}]};
    assign DOC = {mc[{ADDRC,1'b1}], mc[{ADDRC,1'b0}]};
    assign DOD = {md[{ADDRD,1'b1}], md[{ADDRD,1'b0}]};
    always @(posedge clk) if (WE) begin
        {ma[{ADDRD,1'b1}], ma[{ADDRD,1'b0}]} <= DIA;
        {mb[{ADDRD,1'b1}], mb[{ADDRD,1'b0}]} <= DIB;
        {mc[{ADDRD,1'b1}], mc[{ADDRD,1'b0}]} <= DIC;
        {md[{ADDRD,1'b1}], md[{ADDRD,1'b0}]} <= DID;
    end
endmodule
